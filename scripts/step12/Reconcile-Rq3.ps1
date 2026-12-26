param(
    [Parameter(Mandatory = $true)][string]$RunDir,
    [Parameter(Mandatory = $true)][string]$RunId
)

$ErrorActionPreference = "Stop"

$warmPath = Join-Path $RunDir "producer-$RunId-warm.jsonl"
$freshPath = Join-Path $RunDir "producer-$RunId-fresh.jsonl"
$consPath = Join-Path $RunDir "consumer-$RunId.jsonl"
$outPath = Join-Path $RunDir "reconciliation-$RunId.json"

function Load-Jsonl($path) {
    if (-not (Test-Path $path)) { return @() }
    return @(Get-Content $path | Where-Object { $_.Trim() -ne "" } | ForEach-Object { $_ | ConvertFrom-Json })
}

function Get-Pct($arr, $p) {
    if ($arr.Count -eq 0) { return $null }
    $i = [Math]::Max(0, [Math]::Min($arr.Count - 1, [int][Math]::Ceiling(($p / 100.0) * $arr.Count) - 1))
    return [Math]::Round($arr[$i], 3)
}

function Reconcile-Role($role, $prodRows, $consRows) {
    $scheduled      = @($prodRows | Where-Object event -eq 'scheduled'        | Select-Object -ExpandProperty msg_id -Unique | Sort-Object)
    $submitted      = @($prodRows | Where-Object event -eq 'submitted'        | Select-Object -ExpandProperty msg_id -Unique | Sort-Object)
    $preSubmitErr   = @($prodRows | Where-Object event -eq 'pre_submit_error' | Select-Object -ExpandProperty msg_id -Unique | Sort-Object)
    $acked          = @($prodRows | Where-Object event -eq 'acked'            | Select-Object -ExpandProperty msg_id -Unique | Sort-Object)
    $deliveryErr    = @($prodRows | Where-Object event -eq 'delivery_error'   | Select-Object -ExpandProperty msg_id -Unique | Sort-Object)
    $ackMs          = @($prodRows | Where-Object event -eq 'acked'            | ForEach-Object { [double]$_.ack_ms } | Sort-Object)

    $roleCons = @($consRows | Where-Object { $_.event -eq 'consumed' -and $_.producer_role -eq $role -and $_.phase -eq 'measured' })
    $consGroups = $roleCons | Group-Object msg_id
    $consumedUnique = @($consGroups | ForEach-Object { [int]$_.Name } | Sort-Object)
    $dups           = @($consGroups | Where-Object Count -gt 1 | ForEach-Object { [int]$_.Name } | Sort-Object)

    # Key RQ3 distinctions
    $timedOutButConsumed = @($deliveryErr | Where-Object { $_ -in $consumedUnique } | Sort-Object)
    $ackedNotConsumed    = @($acked       | Where-Object { $_ -notin $consumedUnique } | Sort-Object)
    $submittedNotAcked   = @($submitted   | Where-Object { $_ -notin $acked } | Sort-Object)

    return [ordered]@{
        producer_role = $role
        scheduled_count = $scheduled.Count
        submitted_count = $submitted.Count
        pre_submit_error_count = $preSubmitErr.Count
        acked_count = $acked.Count
        delivery_error_count = $deliveryErr.Count
        consumed_unique_count = $consumedUnique.Count
        consumed_total_rows = $roleCons.Count
        duplicate_consumed_ids = $dups
        submitted_timed_out_but_consumed_ids = $timedOutButConsumed
        acked_not_consumed_ids = $ackedNotConsumed
        submitted_not_acked_ids = $submittedNotAcked
        ack_latency_ms = [ordered]@{
            p50 = Get-Pct $ackMs 50
            p95 = Get-Pct $ackMs 95
            max = if ($ackMs.Count -gt 0) { [Math]::Round($ackMs[-1], 3) } else { $null }
        }
    }
}

$warmRows  = Load-Jsonl $warmPath
$freshRows = Load-Jsonl $freshPath
$consRows  = Load-Jsonl $consPath

$summary = [ordered]@{
    run_id = $RunId
    warm = Reconcile-Role "warm" $warmRows $consRows
    fresh = Reconcile-Role "fresh" $freshRows $consRows
}

$json = $summary | ConvertTo-Json -Depth 5
$json | Set-Content -Encoding utf8 $outPath
$json
