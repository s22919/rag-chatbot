<#
    Runs every case in evaluation/testsets/*.yaml against the deployed
    agent via Direct Line, logs raw responses, and flags cases needing
    human review. This is the operational side of CLAUDE.md rule 9
    (hallucination is an accepted residual risk requiring ongoing
    sampling, not a one-time sign-off).

    NOT IMPLEMENTED beyond argument/config handling below — wiring up
    the actual Direct Line conversation loop is tenant/deployment
    specific and needs a live agent to test against, which doesn't
    exist yet. The Direct Line secret itself must come from Key Vault
    (Get-KbSecret) like every other credential in this repo — never
    hardcode it here "just for testing."

    Flags every case for manual review by default rather than
    pretending to auto-grade correctness — auto-grading "did the agent
    hallucinate" reliably is itself an unsolved problem (see FR-11a),
    not something to fake with a naive string match.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Import-Module "$PSScriptRoot/../../provisioning/modules/KbProvisioning.psm1" -Force
Import-KbDotEnv

if (-not (Get-Module -ListAvailable -Name powershell-yaml)) {
    throw "powershell-yaml module not installed. Run: Install-Module powershell-yaml -Scope CurrentUser"
}
Import-Module powershell-yaml -ErrorAction Stop

$testsetPath = Join-Path $PSScriptRoot '..' 'testsets' 'sample-questions.yaml'
$testset = ConvertFrom-Yaml (Get-Content -Path $testsetPath -Raw)

Write-Host "Loaded $($testset.cases.Count) evaluation cases from $testsetPath"

# $directLineSecret = Get-KbSecret -SecretName 'kb-directline-secret'
# TODO: start a Direct Line conversation, post $case.question, capture
# the response + any citations, and write one JSON record per case to
# evaluation/reports/<timestamp>/<case.id>.json. Not implemented — no
# live agent to test this against yet.

$reportDir = Join-Path $PSScriptRoot '..' 'reports' (Get-Date -Format 'yyyy-MM-dd-HHmmss')
Write-Host "Stub: would write per-case results to $reportDir (gitignored — evaluation/reports/* is excluded except .gitkeep, since reports may contain real transcript content)."

foreach ($case in $testset.cases) {
    Write-Host "Would run: [$($case.id)] `"$($case.question)`" (lang=$($case.language), expected_found_in_kb=$($case.expected_found_in_kb))"
}

Write-Host "Dry-run complete. Every case is flagged for manual review by design — see this script's docstring for why auto-grading isn't attempted here."
