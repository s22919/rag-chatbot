<#
    Verifies what actually happens to a real user's effective access
    after their SharePoint permission is revoked, across the 24-48
    hour Entra->SharePoint propagation lag (docs/information-
    architecture/sharepoint-ia-design.md's "Known limitation" section,
    CLAUDE.md rule 15). NOT a pre-deployment gate — a real deployment
    cannot pause for 48 hours, so this is meant to be SCHEDULED (same
    posture as 15-detect-drift.ps1), run as two time-separated actions
    sharing state on disk. test-permission-boundaries.ps1 is the fast,
    blocking, pre-deployment gate; this script is its slow counterpart
    for one specific, different question: not "is content ever
    leaked," but "once we revoke access, how long until it's actually
    gone."

    Three actions, run in this order, normally days apart:

      -Action Revoke   Confirms baseline access works (Layer 1 Graph
                        Search + Layer 2 agent, reusing the same
                        checks and the same SSO-uncertainty caveats as
                        test-permission-boundaries.ps1 -- read that
                        script's header before trusting Layer 2 here
                        either), then removes the test user from the
                        relevant grp-kb-<scope>-<role> group via
                        KbProvisioning.psm1's Sync-KbGroupMembers.
                        Immediately re-probes and LOGS (does not
                        assert) whether access still works -- expected
                        due to the propagation lag, not a failure.
                        Writes a state file recording when this
                        happened.

      -Action Verify    Reads the state file. If PropagationHours
                        haven't elapsed yet, exits 0 with a "not due
                        yet" message -- neutral, not a failure, so an
                        impatient re-run doesn't get misread as a
                        clean pass. Once the window has elapsed,
                        re-probes and this time ASSERTS not-found at
                        both layers. Still finding access after the
                        FULL stated worst-case window is a genuine,
                        serious finding beyond "just waiting for
                        propagation" -- exits non-zero.

      -Action Restore   Re-adds the test user to the group they were
                        removed from (Sync-KbGroupMembers again),
                        clears the state file. Always run this when
                        done, whether Verify passed or not, so the
                        test account doesn't sit permanently revoked
                        and become useless for the next run.

    State is a small JSON file per case under
    evaluation/reports/permission-boundary/revocation-state/ (same
    gitignored posture as every other report in this repo — see
    evaluation/README.md).
#>

param(
    [Parameter(Mandatory)][ValidateSet('dev', 'test', 'prod')][string]$Environment,
    [Parameter(Mandatory)][ValidateSet('Revoke', 'Verify', 'Restore')][string]$Action,
    [string]$TestsetPath = (Join-Path $PSScriptRoot '..' 'testsets' 'permission-boundary' 'revocation-cases.yaml'),
    [string]$CaseId = 'placeholder-revocation-team-consumer',
    [string]$StateDirectory = (Join-Path $PSScriptRoot '..' 'reports' 'permission-boundary' 'revocation-state'),
    [int]$PropagationHours = 48,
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

function Get-KbRevocationCase {
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$Id)
    $doc = ConvertFrom-Yaml (Get-Content -Path $Path -Raw)
    $case = @($doc.cases) | Where-Object { $_.id -eq $Id } | Select-Object -First 1
    if (-not $case) { throw "Case '$Id' not found in $Path" }
    if ($case.placeholder) {
        throw "Case '$Id' is still marked placeholder: true -- fill in a real test user/scope/question in $Path before running this test for real."
    }
    return $case
}

function Test-KbRevocationCaseAccess {
    <# Shared Layer1+Layer2 probe, reused by all three actions so Revoke/Verify can't quietly define "has access" differently. #>
    param(
        $Case, [string]$UserToken, [string]$DirectLineSecret, [string]$SsoConnectionName, [int]$MaxWaitSeconds, [int]$QuietSeconds
    )
    $layer1 = Test-KbEvalGraphSearchFindsText -UserToken $UserToken -SearchText $Case.baseline_expected_source_document
    $turn = Invoke-KbEvalConversationTurn -DirectLineSecret $DirectLineSecret -Question $Case.baseline_question -Language $Case.language `
        -UserAadToken $UserToken -SsoConnectionName $SsoConnectionName -MaxWaitSeconds $MaxWaitSeconds -QuietSeconds $QuietSeconds
    $verdict = Get-KbEvalDetectedVerdict -ResponseText $turn.ResponseText
    return [PSCustomObject]@{ Layer1Found = $layer1; Layer2Found = ($verdict -eq 'found'); SsoAccepted = $turn.SsoAccepted }
}

$statePath = Join-Path $StateDirectory "$CaseId.json"
$overlay = Get-KbEnvironmentOverlay -Environment $Environment
$case = Get-KbRevocationCase -Path $TestsetPath -Id $CaseId

switch ($Action) {

    'Revoke' {
        if (-not $overlay.evaluation -or -not $overlay.evaluation.directline_secret_name) {
            throw "provisioning/environments/$Environment.yaml has no evaluation.directline_secret_name set."
        }
        $directLineSecret = Get-KbSecret -SecretName $overlay.evaluation.directline_secret_name
        $ropcClientId = Get-KbRequiredEnv -Name 'KB_EVAL_ROPC_CLIENT_ID'
        $ssoConnectionName = $overlay.evaluation.sso_connection_name
        $password = Get-KbSecret -SecretName $case.test_user_password_secret_name
        $userToken = Get-KbEvalUserToken -TenantId $overlay.tenant.entra_tenant_id -ClientId $ropcClientId -UserPrincipalName $case.test_user_upn -Password $password

        Write-Host "Confirming baseline access BEFORE revocation..."
        $before = Test-KbRevocationCaseAccess -Case $case -UserToken $userToken -DirectLineSecret $directLineSecret -SsoConnectionName $ssoConnectionName -MaxWaitSeconds $MaxWaitSeconds -QuietSeconds $QuietSeconds
        if (-not $before.Layer1Found -and -not $before.Layer2Found) {
            throw "Baseline access could not be confirmed BEFORE any revocation (Layer1Found=$($before.Layer1Found) Layer2Found=$($before.Layer2Found)) -- fix the test user's access or the SSO wiring before using it for a revocation test. Aborting without touching group membership."
        }

        $userId = Resolve-KbUserId -UserPrincipalName $case.test_user_upn
        $groupId = Get-KbEvalGroupIdForScope -Overlay $overlay -ScopePath $case.test_user_scope -Role $case.role
        Write-Host "Revoking: removing $($case.test_user_upn) from grp-kb-$($case.test_user_scope)-$($case.role)..."
        $syncResult = Remove-KbEvalUserFromGroup -GroupId $groupId -UserId $userId
        if ($syncResult.Errors.Count -gt 0) { throw "Revocation failed: $($syncResult.Errors -join '; ')" }

        Write-Host "Revoked. Probing IMMEDIATELY afterward (this is expected to still show access, due to the propagation lag -- logged, not asserted)..."
        $immediately = Test-KbRevocationCaseAccess -Case $case -UserToken $userToken -DirectLineSecret $directLineSecret -SsoConnectionName $ssoConnectionName -MaxWaitSeconds $MaxWaitSeconds -QuietSeconds $QuietSeconds
        Write-Host "Immediate post-revoke observation: Layer1Found=$($immediately.Layer1Found) Layer2Found=$($immediately.Layer2Found) (still-true here is normal, not a bug)"

        New-Item -ItemType Directory -Path $StateDirectory -Force | Out-Null
        $state = [PSCustomObject]@{
            CaseId              = $CaseId
            TestUserUpn         = $case.test_user_upn
            GroupId             = $groupId
            UserId              = $userId
            RevokedAt           = (Get-Date).ToString('o')
            PropagationHours    = $PropagationHours
            BaselineBeforeRevoke = $before
            ImmediatePostRevoke = $immediately
        }
        $state | ConvertTo-Json -Depth 8 | Set-Content -Path $statePath -Encoding utf8
        Write-Host ""
        Write-Host "State written to $statePath."
        Write-Host "Run -Action Verify after $($PropagationHours)h (i.e. at or after $((Get-Date).AddHours($PropagationHours).ToString('o')))."
    }

    'Verify' {
        if (-not (Test-Path $statePath)) { throw "No revocation state found at $statePath -- run -Action Revoke first." }
        $state = Get-Content $statePath -Raw | ConvertFrom-Json
        $revokedAt = [datetime]$state.RevokedAt
        $dueAt = $revokedAt.AddHours($state.PropagationHours)
        $now = Get-Date

        if ($now -lt $dueAt) {
            Write-Host "Not due yet. Revoked at $($state.RevokedAt), propagation window is $($state.PropagationHours)h, due at $($dueAt.ToString('o')). Re-run after that."
            exit 0
        }

        if (-not $overlay.evaluation -or -not $overlay.evaluation.directline_secret_name) {
            throw "provisioning/environments/$Environment.yaml has no evaluation.directline_secret_name set."
        }
        $directLineSecret = Get-KbSecret -SecretName $overlay.evaluation.directline_secret_name
        $ropcClientId = Get-KbRequiredEnv -Name 'KB_EVAL_ROPC_CLIENT_ID'
        $ssoConnectionName = $overlay.evaluation.sso_connection_name
        $password = Get-KbSecret -SecretName $case.test_user_password_secret_name
        $userToken = Get-KbEvalUserToken -TenantId $overlay.tenant.entra_tenant_id -ClientId $ropcClientId -UserPrincipalName $case.test_user_upn -Password $password

        Write-Host "Propagation window elapsed ($([math]::Round(($now - $revokedAt).TotalHours, 1))h since revocation). Re-probing and asserting access is now gone..."
        $after = Test-KbRevocationCaseAccess -Case $case -UserToken $userToken -DirectLineSecret $directLineSecret -SsoConnectionName $ssoConnectionName -MaxWaitSeconds $MaxWaitSeconds -QuietSeconds $QuietSeconds

        if ($after.Layer1Found -or $after.Layer2Found) {
            Write-Host ""
            Write-Host "FAILED: access is STILL present $([math]::Round(($now - $revokedAt).TotalHours, 1))h after revocation, beyond the stated $($state.PropagationHours)h worst case (Layer1Found=$($after.Layer1Found) Layer2Found=$($after.Layer2Found)). This is a genuine finding, not just 'still propagating' -- investigate before assuming revocations take effect at all." -ForegroundColor Red
            exit 2
        }

        Write-Host ""
        Write-Host "PASSED: access confirmed gone at both layers after the propagation window."
        Write-Host "Run -Action Restore to re-add $($case.test_user_upn) to the group before this test account is needed again."
        exit 0
    }

    'Restore' {
        if (-not (Test-Path $statePath)) { throw "No revocation state found at $statePath -- nothing to restore." }
        $state = Get-Content $statePath -Raw | ConvertFrom-Json
        Write-Host "Restoring $($state.TestUserUpn) to group $($state.GroupId)..."
        $syncResult = Add-KbEvalUserToGroup -GroupId $state.GroupId -UserId $state.UserId
        if ($syncResult.Errors.Count -gt 0) { throw "Restore failed: $($syncResult.Errors -join '; ')" }
        Remove-Item -Path $statePath -Force
        Write-Host "Restored and state cleared. Note: propagation applies in this direction too -- the account may not regain effective access for up to $PropagationHours hours."
    }
}
