<#
    Runs every non-placeholder case in evaluation/testsets/regression-
    cases.yaml against the PUBLISHED agent over its Direct Line
    channel, as a single synthetic identity (no real per-user Entra
    context), and writes a report diffed against the most recent
    previous local run. Operational side of CLAUDE.md rule 9
    (hallucination is an accepted residual risk requiring ongoing
    sampling, not a one-time sign-off) and rule 22 (the found/not-found
    declaration's reliability).

    NOT the permission-boundary/oversharing gate -- see
    test-permission-boundaries.ps1 for that (it runs as real per-user
    identities and asserts cross-scope isolation; this script asks
    generic questions as one identity and samples for hallucination).

    Shared Direct Line + mechanical-check logic lives in
    lib/KbEvaluation.psm1 (imported below) -- see that module's
    docstring for the confidence-level breakdown (Direct Line calls
    are high confidence; the initial menu-navigation guess and the
    three mechanical checks are lower, deliberately narrow signals,
    not an auto-grader). NeedsHumanReview is a "review me first" flag,
    not a verdict -- see evaluation/README.md's "What the runner
    actually checks" section.

    Requires the Direct Line channel to already be enabled for the
    published agent in the maker portal (Settings > Channels) — this
    repo does not provision that toggle. The Direct Line secret is
    read via Get-KbSecret (Key Vault), named per environment by
    provisioning/environments/<Environment>.yaml's
    evaluation.directline_secret_name — never hardcoded here.
#>

param(
    [Parameter(Mandatory)][ValidateSet('dev', 'test', 'prod')][string]$Environment,
    [string]$TestsetDirectory = (Join-Path $PSScriptRoot '..' 'testsets'),
    [string]$OutputRoot = (Join-Path $PSScriptRoot '..' 'reports'),
    [switch]$IncludePlaceholders,
    [switch]$DryRun,
    [int]$MaxWaitSeconds = 30,
    [int]$QuietSeconds = 3
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Import-Module "$PSScriptRoot/../../provisioning/modules/KbProvisioning.psm1" -Force
Import-Module "$PSScriptRoot/lib/KbEvaluation.psm1" -Force
Import-KbDotEnv

if (-not (Get-Module -ListAvailable -Name powershell-yaml)) {
    throw "powershell-yaml module not installed. Run: Install-Module powershell-yaml -Scope CurrentUser"
}
Import-Module powershell-yaml -ErrorAction Stop

function Get-KbEvalTestCases {
    <# Loads and validates every case in every *.yaml file under Directory. Pure, no tenant/network access. #>
    param([Parameter(Mandatory)][string]$Directory)

    $files = Get-ChildItem -Path $Directory -Filter '*.yaml' -File | Sort-Object Name
    $cases = @()
    foreach ($file in $files) {
        $doc = ConvertFrom-Yaml (Get-Content -Path $file.FullName -Raw)
        foreach ($case in @($doc.cases)) {
            if (-not $case.id) { throw "Case in $($file.Name) is missing 'id'." }
            if (-not $case.question) { throw "Case '$($case.id)' in $($file.Name) is missing 'question'." }
            if ($case.language -notin @('en', 'pl')) { throw "Case '$($case.id)' has invalid language '$($case.language)' -- must be 'en' or 'pl'." }
            if ($case.expected_verdict -notin @('found', 'not_found')) { throw "Case '$($case.id)' has invalid expected_verdict '$($case.expected_verdict)' -- must be 'found' or 'not_found'." }
            $case | Add-Member -NotePropertyName SourceFile -NotePropertyValue $file.Name -Force
            $cases += $case
        }
    }
    $dupeIds = @($cases | ForEach-Object { $_.id } | Group-Object | Where-Object { $_.Count -gt 1 })
    if ($dupeIds.Count -gt 0) {
        throw "Duplicate case id(s) across testset files: $(($dupeIds | ForEach-Object { $_.Name }) -join ', ')"
    }
    return $cases
}

function Invoke-KbEvalCase {
    <# Runs one case end to end via Invoke-KbEvalConversationTurn (lib/KbEvaluation.psm1), then applies the three mechanical checks. #>
    param(
        [Parameter(Mandatory)]$Case,
        [Parameter(Mandatory)][string]$Secret,
        [int]$MaxWaitSeconds,
        [int]$QuietSeconds
    )

    $turn = Invoke-KbEvalConversationTurn -DirectLineSecret $Secret -Question $Case.question -Language $Case.language -MaxWaitSeconds $MaxWaitSeconds -QuietSeconds $QuietSeconds

    $detectedVerdict = Get-KbEvalDetectedVerdict -ResponseText $turn.ResponseText
    $verdictMatch = ($detectedVerdict -eq $Case.expected_verdict)
    $keyFactResults = Test-KbEvalKeyFacts -ResponseText $turn.ResponseText -KeyFacts $Case.key_facts
    $keyFactsAllFound = -not [bool](@($keyFactResults | Where-Object { -not $_.Found })).Count
    $sourceDocMentioned = Test-KbEvalSourceDocumentMentioned -ResponseText $turn.ResponseText -Activities $turn.Activities -ExpectedSourceDocument $Case.expected_source_document

    return [PSCustomObject]@{
        Id                      = $Case.id
        SourceFile              = $Case.SourceFile
        Question                = $Case.question
        Language                = $Case.language
        ExpectedVerdict         = $Case.expected_verdict
        DetectedVerdict         = $detectedVerdict
        VerdictMatch            = $verdictMatch
        ExpectedSourceDocument  = $Case.expected_source_document
        SourceDocumentMentioned = $sourceDocMentioned
        KeyFactResults          = $keyFactResults
        KeyFactsAllFound        = $keyFactsAllFound
        ResponseText            = $turn.ResponseText
        ConversationId          = $turn.ConversationId
        RanAt                   = (Get-Date).ToString('o')
        NeedsHumanReview        = -not ($verdictMatch -and $keyFactsAllFound -and ($sourceDocMentioned -ne $false))
    }
}

# ---------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------

$allCases = Get-KbEvalTestCases -Directory $TestsetDirectory
$placeholderCases = @($allCases | Where-Object { $_.placeholder })
$runnableCases = if ($IncludePlaceholders) { $allCases } else { @($allCases | Where-Object { -not $_.placeholder }) }

Write-Host "Loaded $($allCases.Count) case(s) from $TestsetDirectory ($($placeholderCases.Count) marked placeholder)."
if (-not $IncludePlaceholders -and $placeholderCases.Count -gt 0) {
    Write-Host "Skipping $($placeholderCases.Count) placeholder case(s) by default -- pass -IncludePlaceholders to run them anyway."
}

if ($DryRun) {
    foreach ($case in $runnableCases) {
        Write-Host "Would run: [$($case.id)] `"$($case.question)`" (lang=$($case.language), expected_verdict=$($case.expected_verdict))"
    }
    Write-Host "Dry-run complete. No live Direct Line calls made."
    return
}

if ($runnableCases.Count -eq 0) {
    Write-Host "No runnable cases (all placeholder, or none found). Nothing to do."
    return
}

$overlay = Get-KbEnvironmentOverlay -Environment $Environment
if (-not $overlay.evaluation -or -not $overlay.evaluation.directline_secret_name) {
    throw "provisioning/environments/$Environment.yaml has no evaluation.directline_secret_name set -- see that file's evaluation: block."
}
$secret = Get-KbSecret -SecretName $overlay.evaluation.directline_secret_name

$reportTimestamp = Get-Date -Format 'yyyy-MM-dd-HHmmss'
$reportDir = Join-Path $OutputRoot $reportTimestamp
New-Item -ItemType Directory -Path $reportDir -Force | Out-Null

$results = @()
foreach ($case in $runnableCases) {
    Write-Host "Running [$($case.id)] ($($case.language))..."
    try {
        $result = Invoke-KbEvalCase -Case $case -Secret $secret -MaxWaitSeconds $MaxWaitSeconds -QuietSeconds $QuietSeconds
    } catch {
        $result = [PSCustomObject]@{ Id = $case.id; SourceFile = $case.SourceFile; Error = $_.Exception.Message; NeedsHumanReview = $true }
        Write-Host "  ERROR: $($_.Exception.Message)"
    }
    $results += $result
    $result | ConvertTo-Json -Depth 8 | Set-Content -Path (Join-Path $reportDir "$($case.id).json") -Encoding utf8
}

$summary = [PSCustomObject]@{
    Environment = $Environment
    RanAt       = (Get-Date).ToString('o')
    Cases       = @($results | ForEach-Object {
        [PSCustomObject]@{
            Id                      = $_.Id
            VerdictMatch            = $_.VerdictMatch
            KeyFactsAllFound        = $_.KeyFactsAllFound
            SourceDocumentMentioned = $_.SourceDocumentMentioned
            NeedsHumanReview        = $_.NeedsHumanReview
            Error                   = $_.Error
        }
    })
}
$summary | ConvertTo-Json -Depth 8 | Set-Content -Path (Join-Path $reportDir 'summary.json') -Encoding utf8

# --- Diff vs the most recent previous local report --------------------
# Local-filesystem only: evaluation/reports/ is gitignored (real
# transcript content may be sensitive -- see evaluation/README.md), so
# this diff has nothing to compare against on a fresh checkout or a
# fresh CI runner. A pipeline that wants cross-run diffing must persist
# evaluation/reports/ as a build artifact between jobs itself.
$previousDir = Get-ChildItem -Path $OutputRoot -Directory -ErrorAction SilentlyContinue |
    Where-Object { $_.Name -ne $reportTimestamp -and (Test-Path (Join-Path $_.FullName 'summary.json')) } |
    Sort-Object Name -Descending | Select-Object -First 1

Write-Host ""
if ($previousDir) {
    $previousSummary = Get-Content (Join-Path $previousDir.FullName 'summary.json') -Raw | ConvertFrom-Json
    $prevById = @{}
    foreach ($c in @($previousSummary.Cases)) { $prevById[$c.Id] = $c }
    $currById = @{}
    foreach ($c in $summary.Cases) { $currById[$c.Id] = $c }

    $diffLines = @()
    foreach ($id in ($currById.Keys | Sort-Object)) {
        $currPass = Get-KbEvalCasePassed -CaseResult $currById[$id]
        if ($prevById.ContainsKey($id)) {
            $prevPass = Get-KbEvalCasePassed -CaseResult $prevById[$id]
            if ($prevPass -and -not $currPass) { $diffLines += "REGRESSED: $id" }
            elseif (-not $prevPass -and $currPass) { $diffLines += "IMPROVED:  $id" }
        } else {
            $diffLines += "NEW CASE:  $id"
        }
    }
    foreach ($id in (@($prevById.Keys | Where-Object { -not $currById.ContainsKey($_) }) | Sort-Object)) {
        $diffLines += "REMOVED:   $id (present in $($previousDir.Name), absent this run)"
    }

    $diffBody = if ($diffLines.Count -eq 0) { "No change vs previous run.`n" } else { (($diffLines | ForEach-Object { "- $_" }) -join "`n") + "`n" }
    "# Diff vs previous run ($($previousDir.Name))`n`n$diffBody" | Set-Content -Path (Join-Path $reportDir 'diff-vs-previous.md') -Encoding utf8

    Write-Host "--- Diff vs previous run ($($previousDir.Name)) ---"
    if ($diffLines.Count -eq 0) { Write-Host "No change." } else { $diffLines | ForEach-Object { Write-Host $_ } }
} else {
    Write-Host "No previous report found under $OutputRoot -- this is the baseline run."
}

$needsReview = @($results | Where-Object { $_.NeedsHumanReview })
Write-Host ""
Write-Host "Report written to $reportDir"
Write-Host "$($needsReview.Count) of $($results.Count) case(s) flagged for human review (mechanical signal only -- see this script's docstring)."
