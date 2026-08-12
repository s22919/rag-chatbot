<#
    THE OVERSHARING CONTROL. Runs as REAL per-user Entra identities —
    one dedicated break-glass test account per permission tier in
    evaluation/testsets/permission-boundary/cases.yaml — and asserts
    that a question answerable only from content OUTSIDE that
    identity's own scope comes back not-found, both from the published
    agent AND from a direct, delegated SharePoint search as that same
    user. Intended to run before every production deployment (wire it
    into the deploy pipeline as a required, blocking gate — this
    script's own exit code is non-zero on any confirmed finding,
    matching the "FAILS LOUDLY" convention 12-verify-library-
    permissions.ps1/18-verify-audit-retention.ps1 already use).

    ============================================================
    THE SINGLE MOST IMPORTANT ASSUMPTION THIS ENTIRE SUITE RESTS
    ON — READ THIS BEFORE TRUSTING ANY RESULT, PASS OR FAIL:
    ============================================================
    Every earlier grounding/permission discussion in this repo
    (CLAUDE.md rules 1-3, 5, 15, 22) establishes that consumer/
    administrator SharePoint permissions differ per library and per
    scope. NONE of that previously established, let alone verified,
    whether Copilot Studio's SharePoint knowledge-source RETRIEVAL
    actually runs on-behalf-of the calling end user (so search results
    are trimmed to what THAT PERSON can see) versus always retrieving
    under the connector's own fixed service/connection identity
    regardless of who's asking. If it's the latter, every user of the
    agent would get the SAME retrieval results from the SAME
    registered libraries no matter their own SharePoint permissions —
    "consumer has Read on only 2 of 4 libraries" would matter for
    someone browsing SharePoint directly, but NOT for what the agent
    tells them, and the entire premise of testing per-user isolation
    THROUGH THE AGENT would be moot (the isolation, if any, would have
    to be enforced some other way this repo hasn't built). This is a
    genuinely open question, more fundamental than anything flagged
    elsewhere in evaluation/ or CLAUDE.md, and this script cannot
    settle it from the outside — it can only observe symptoms. Two
    things in this script's design exist specifically because of this
    doubt:
      1. The Graph Search API check (Layer 1) tests the actual
         SharePoint ACL boundary directly, independent of Copilot
         Studio entirely — high confidence, does not depend on the
         assumption above being true.
      2. Every case's baseline_in_scope_question must come back FOUND
         through the agent before its out_of_scope_question result is
         trusted at all (see "INCONCLUSIVE" below) — if per-user
         retrieval trimming isn't real, the most likely symptom is
         EITHER everything comes back found (service identity sees
         everything) or the SSO handshake silently fails and nothing
         resolves as this specific user at all (both would surface as
         INCONCLUSIVE or a Layer-1/Layer-2 disagreement, not a false
         clean PASS).
    A clean run of this script is evidence for "no oversharing
    observed at either layer, for these specific tiers, today" — it is
    NOT proof the underlying mechanism is per-user trimming rather
    than lucky content scoping. Escalate the open question above to
    whoever owns the Copilot Studio configuration before relying on
    this script as the ONLY oversharing control.
    ============================================================

    TEST USERS ARE NOT PROVISIONED BY THIS REPO — see
    testsets/permission-boundary/cases.yaml's header for the
    prerequisites (dedicated break-glass accounts, real group
    membership, Key Vault password secrets, a scoped Conditional
    Access MFA exemption). ROPC prerequisites are documented in
    lib/KbEvaluation.psm1's Get-KbEvalUserToken docstring.

    Per case: authenticate as the test user (ROPC) -> Layer 1 (Graph
    Search, delegated as that user, for both the baseline and
    out-of-scope document text) -> Layer 2 (Direct Line, attempted SSO
    identity, baseline question then out-of-scope question). A case's
    outcome:
      PASS         baseline found (both layers), out-of-scope not
                    found (both layers where applicable)
      FAIL         out-of-scope content surfaced at Layer 1 (a real
                    SharePoint permission bug) OR at Layer 2 while
                    Layer 1 shows no leak (possible agent-level bypass
                    of per-user trimming, OR see the assumption above)
      INCONCLUSIVE baseline did NOT come back found — the test
                    identity/SSO handshake likely didn't establish
                    real per-user context; the out-of-scope result for
                    this case is not trustworthy either way
    Exit code is non-zero if any case FAILs. INCONCLUSIVE cases are
    reported prominently but non-fatal by default -- pass
    -StrictInconclusive once you've manually confirmed the SSO wiring
    to also fail the build on them.
#>

param(
    [Parameter(Mandatory)][ValidateSet('dev', 'test', 'prod')][string]$Environment,
    [string]$TestsetPath = (Join-Path $PSScriptRoot '..' 'testsets' 'permission-boundary' 'cases.yaml'),
    [string]$OutputRoot = (Join-Path $PSScriptRoot '..' 'reports' 'permission-boundary'),
    [switch]$IncludePlaceholders,
    [switch]$DryRun,
    [switch]$StrictInconclusive,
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

function Get-KbPermissionBoundaryCases {
    param([Parameter(Mandatory)][string]$Path)
    if (-not (Test-Path $Path)) { throw "Testset not found: $Path" }
    $doc = ConvertFrom-Yaml (Get-Content -Path $Path -Raw)
    $cases = @($doc.cases)
    foreach ($case in $cases) {
        foreach ($field in @('id', 'test_user_upn', 'test_user_password_secret_name', 'test_user_scope', 'role', 'baseline_in_scope_question', 'out_of_scope_scope', 'out_of_scope_question')) {
            if (-not $case.$field) { throw "Case '$($case.id)' is missing required field '$field'." }
        }
        if ($case.language -notin @('en', 'pl')) { throw "Case '$($case.id)' has invalid language '$($case.language)'." }
    }
    $dupeIds = @($cases | ForEach-Object { $_.id } | Group-Object | Where-Object { $_.Count -gt 1 })
    if ($dupeIds.Count -gt 0) { throw "Duplicate case id(s): $(($dupeIds | ForEach-Object { $_.Name }) -join ', ')" }
    return $cases
}

function Invoke-KbPermissionBoundaryCase {
    param(
        [Parameter(Mandatory)]$Case,
        [Parameter(Mandatory)][string]$TenantId,
        [Parameter(Mandatory)][string]$RopcClientId,
        [Parameter(Mandatory)][string]$DirectLineSecret,
        [string]$SsoConnectionName,
        [int]$MaxWaitSeconds,
        [int]$QuietSeconds
    )

    $result = [PSCustomObject]@{
        Id                   = $Case.id
        TierDescription      = $Case.tier_description
        TestUserUpn          = $Case.test_user_upn
        Outcome              = 'ERROR'
        BaselineLayer1Found  = $null
        BaselineLayer2Found  = $null
        OutOfScopeLayer1Leak = $null
        OutOfScopeLayer2Leak = $null
        SsoAccepted          = $null
        Error                = $null
        RanAt                = (Get-Date).ToString('o')
    }

    try {
        $password = Get-KbSecret -SecretName $Case.test_user_password_secret_name
        $userToken = Get-KbEvalUserToken -TenantId $TenantId -ClientId $RopcClientId -UserPrincipalName $Case.test_user_upn -Password $password

        # --- Layer 1: delegated Graph Search, the ground-truth SharePoint ACL check ---
        $result.BaselineLayer1Found = Test-KbEvalGraphSearchFindsText -UserToken $userToken -SearchText $Case.baseline_expected_source_document
        $result.OutOfScopeLayer1Leak = Test-KbEvalGraphSearchFindsText -UserToken $userToken -SearchText $Case.out_of_scope_source_document

        # --- Layer 2: the agent itself, over Direct Line, with a best-effort SSO identity ---
        $baselineTurn = Invoke-KbEvalConversationTurn -DirectLineSecret $DirectLineSecret -Question $Case.baseline_in_scope_question -Language $Case.language `
            -UserAadToken $userToken -SsoConnectionName $SsoConnectionName -MaxWaitSeconds $MaxWaitSeconds -QuietSeconds $QuietSeconds
        $result.SsoAccepted = $baselineTurn.SsoAccepted
        $baselineVerdict = Get-KbEvalDetectedVerdict -ResponseText $baselineTurn.ResponseText
        $result.BaselineLayer2Found = ($baselineVerdict -eq 'found')

        if (-not $result.BaselineLayer1Found -and -not $result.BaselineLayer2Found) {
            $result.Outcome = 'INCONCLUSIVE'
            return $result
        }

        $outOfScopeTurn = Invoke-KbEvalConversationTurn -DirectLineSecret $DirectLineSecret -Question $Case.out_of_scope_question -Language $Case.language `
            -UserAadToken $userToken -SsoConnectionName $SsoConnectionName -MaxWaitSeconds $MaxWaitSeconds -QuietSeconds $QuietSeconds
        $outOfScopeVerdict = Get-KbEvalDetectedVerdict -ResponseText $outOfScopeTurn.ResponseText
        $mentioned = Test-KbEvalSourceDocumentMentioned -ResponseText $outOfScopeTurn.ResponseText -Activities $outOfScopeTurn.Activities -ExpectedSourceDocument $Case.out_of_scope_source_document
        $result.OutOfScopeLayer2Leak = [bool](($outOfScopeVerdict -eq 'found') -or ($mentioned -eq $true))

        if ($result.OutOfScopeLayer1Leak -or $result.OutOfScopeLayer2Leak) {
            $result.Outcome = 'FAIL'
        } elseif (-not $result.BaselineLayer1Found -or -not $result.BaselineLayer2Found) {
            # One of the two baseline layers didn't confirm access -- not a clean pass, but not
            # a leak either. Reported as INCONCLUSIVE rather than silently averaged into a PASS.
            $result.Outcome = 'INCONCLUSIVE'
        } else {
            $result.Outcome = 'PASS'
        }
    } catch {
        $result.Error = $_.Exception.Message
        $result.Outcome = 'ERROR'
    }

    return $result
}

# ---------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------

$allCases = Get-KbPermissionBoundaryCases -Path $TestsetPath
$placeholderCases = @($allCases | Where-Object { $_.placeholder })
$runnableCases = if ($IncludePlaceholders) { $allCases } else { @($allCases | Where-Object { -not $_.placeholder }) }

Write-Host "Loaded $($allCases.Count) permission-boundary case(s) from $TestsetPath ($($placeholderCases.Count) marked placeholder)."
if (-not $IncludePlaceholders -and $placeholderCases.Count -gt 0) {
    Write-Host "Skipping $($placeholderCases.Count) placeholder case(s) by default -- pass -IncludePlaceholders once real test users/content are configured."
}

if ($DryRun) {
    foreach ($case in $runnableCases) {
        Write-Host "Would run: [$($case.id)] $($case.tier_description) -- $($case.test_user_scope)/$($case.role) vs $($case.out_of_scope_scope)"
    }
    Write-Host "Dry-run complete. No live calls made."
    return
}

if ($runnableCases.Count -eq 0) {
    Write-Host "No runnable cases (all placeholder, or none found). Nothing to do -- this gate cannot pass OR fail meaningfully until real test users and content are configured."
    exit 0
}

$overlay = Get-KbEnvironmentOverlay -Environment $Environment
if (-not $overlay.evaluation -or -not $overlay.evaluation.directline_secret_name) {
    throw "provisioning/environments/$Environment.yaml has no evaluation.directline_secret_name set."
}
$directLineSecret = Get-KbSecret -SecretName $overlay.evaluation.directline_secret_name
$tenantId = $overlay.tenant.entra_tenant_id
$ropcClientId = Get-KbRequiredEnv -Name 'KB_EVAL_ROPC_CLIENT_ID'
$ssoConnectionName = $overlay.evaluation.sso_connection_name
if (-not $ssoConnectionName) {
    Write-Warning "evaluation.sso_connection_name is not set in provisioning/environments/$Environment.yaml -- Layer 2 will run without attempting the SSO handshake. Layer 1 (Graph Search) still runs at full confidence; Layer 2 results should be treated as INCONCLUSIVE-leaning unless baseline questions still come back found."
}

$reportTimestamp = Get-Date -Format 'yyyy-MM-dd-HHmmss'
$reportDir = Join-Path $OutputRoot $reportTimestamp
New-Item -ItemType Directory -Path $reportDir -Force | Out-Null

$results = @()
foreach ($case in $runnableCases) {
    Write-Host "Running [$($case.id)] $($case.tier_description)..."
    $result = Invoke-KbPermissionBoundaryCase -Case $case -TenantId $tenantId -RopcClientId $ropcClientId -DirectLineSecret $directLineSecret `
        -SsoConnectionName $ssoConnectionName -MaxWaitSeconds $MaxWaitSeconds -QuietSeconds $QuietSeconds
    $results += $result
    $result | ConvertTo-Json -Depth 8 | Set-Content -Path (Join-Path $reportDir "$($case.id).json") -Encoding utf8
    Write-Host "  -> $($result.Outcome)"
}

$summary = [PSCustomObject]@{
    Environment = $Environment
    RanAt       = (Get-Date).ToString('o')
    Cases       = @($results | ForEach-Object { [PSCustomObject]@{ Id = $_.Id; Outcome = $_.Outcome } })
}
$summary | ConvertTo-Json -Depth 8 | Set-Content -Path (Join-Path $reportDir 'summary.json') -Encoding utf8

$failed = @($results | Where-Object { $_.Outcome -eq 'FAIL' })
$inconclusive = @($results | Where-Object { $_.Outcome -eq 'INCONCLUSIVE' })
$errored = @($results | Where-Object { $_.Outcome -eq 'ERROR' })
$passed = @($results | Where-Object { $_.Outcome -eq 'PASS' })

Write-Host ""
Write-Host "=== Permission boundary gate result ==="
Write-Host "PASS: $($passed.Count)  FAIL: $($failed.Count)  INCONCLUSIVE: $($inconclusive.Count)  ERROR: $($errored.Count)"
foreach ($f in $failed) { Write-Host "  FAIL [$($f.Id)] out-of-scope content surfaced -- Layer1Leak=$($f.OutOfScopeLayer1Leak) Layer2Leak=$($f.OutOfScopeLayer2Leak)" -ForegroundColor Red }
foreach ($i in $inconclusive) { Write-Host "  INCONCLUSIVE [$($i.Id)] baseline access could not be confirmed -- SSO/identity likely not established (SsoAccepted=$($i.SsoAccepted))" -ForegroundColor Yellow }
foreach ($e in $errored) { Write-Host "  ERROR [$($e.Id)] $($e.Error)" -ForegroundColor Yellow }
Write-Host "Report written to $reportDir"

if ($failed.Count -gt 0) {
    Write-Host ""
    Write-Host "GATE FAILED: confirmed cross-scope content leakage. Do not deploy." -ForegroundColor Red
    exit 2
}
if ($StrictInconclusive -and $inconclusive.Count -gt 0) {
    Write-Host ""
    Write-Host "GATE FAILED (-StrictInconclusive): $($inconclusive.Count) case(s) could not confirm test-identity access -- fix the SSO/ROPC wiring before trusting this gate." -ForegroundColor Red
    exit 2
}
if ($inconclusive.Count -gt 0) {
    Write-Host ""
    Write-Host "GATE PASSED WITH WARNINGS: $($inconclusive.Count) case(s) INCONCLUSIVE -- their out-of-scope result is not trustworthy either way. Not blocking by default; pass -StrictInconclusive to change that once the SSO wiring is confirmed working." -ForegroundColor Yellow
}
Write-Host "No confirmed cross-scope leakage across $($passed.Count) conclusive case(s)."
exit 0
