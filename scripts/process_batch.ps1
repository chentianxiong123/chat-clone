param(
    [Parameter(Mandatory=$true)]
    [string]$BatchId,
    [string]$QueueRoot = "D:\files\qwen-chat\data\agent_queues\api_allowed_60m",
    [string]$CpaUrl = "http://127.0.0.1:8317/v1/chat/completions",
    [string]$ApiKey = $env:CPA_API_KEY,
    [string]$Model = "agnes-2.0-flash"
)

$batchDir = "$QueueRoot\batches\$BatchId"
if (-not (Test-Path $batchDir)) {
    Write-Error "Batch folder not found: $batchDir"
    exit 1
}

# Read task prompt
$promptPath = "$QueueRoot\PROMPT.md"
$systemPrompt = "你是一个聊天切割质检员。`n`n"
$systemPrompt += (Get-Content $promptPath -Encoding utf8 -Raw)

$jobs = Get-ChildItem "$batchDir\*.job.json"
$total = $jobs.Count
$processed = 0

Write-Output "[$BatchId] Processing $total jobs..."

foreach ($job in $jobs) {
    $decisionPath = "$batchDir\$($job.BaseName).decision.json"
    
    # Skip if already done
    if (Test-Path $decisionPath) {
        Write-Output "  SKIP $($job.Name) (already done)"
        $processed++
        continue
    }

    try {
        $jobData = Get-Content $job.FullName -Encoding utf8 -Raw
        $jobJson = $jobData | ConvertFrom-Json

        $boundaries = $jobJson.candidate_boundaries
        if (-not $boundaries -or $boundaries.Count -eq 0) {
            # No boundaries - write empty decision
            $decision = @{
                job_id = $jobJson.job_id
                decisions = @()
                extra_cuts = @()
            }
            $decision | ConvertTo-Json -Compress | Set-Content $decisionPath -Encoding utf8
            Write-Output "  DONE $($job.Name) (0 boundaries, skip)"
            $processed++
            continue
        }

        # Build messages for LLM
        $messages = @()
        $messages += @{ role = "system"; content = $systemPrompt }
        
        $userContent = "## Job: $($jobJson.job_id)`n`n"
        $userContent += "### 待判断的边界点：`n"
        foreach ($b in $boundaries) {
            $userContent += "- boundary_id: $($b.boundary_id)`n"
            $userContent += "  left_message_index: $($b.left_message_index)`n"
            $userContent += "  right_message_index: $($b.right_message_index)`n"
            $userContent += "  left_speaker: $($b.left_speaker)`n"
            $userContent += "  right_speaker: $($b.right_speaker)`n"
            $userContent += "  left_content_preview: $($b.left_content_preview)`n"
            $userContent += "  right_content_preview: $($b.right_content_preview)`n`n"
        }
        
        $userContent += "### 判断准则：`n"
        $userContent += "对每个边界，判断从这里切开后，右侧片段是否还能作为独立训练上下文继续使用（不会断连、能看懂）。`n"
        $userContent += "- 能独立 → cut`n"
        $userContent += "- 不能独立 → keep`n"
        $userContent += "- 不确定 → keep`n"
        $userContent += "返回 JSON 格式：`n"
        $userContent += '{"job_id":"...","decisions":[{"boundary_id":"...","decision":"cut|keep|uncertain","confidence":0.0,"reason":"不超过30字，不引用原文"}],"extra_cuts":[]}'
        
        $messages += @{ role = "user"; content = $userContent }

        # Call CPA API
        $body = @{
            model = $Model
            messages = $messages
            temperature = 0.1
            max_tokens = 4096
        } | ConvertTo-Json -Depth 10

        $headers = @{
            "Authorization" = "Bearer $ApiKey"
            "Content-Type" = "application/json"
        }

        $response = Invoke-RestMethod -Uri $CpaUrl -Method Post -Headers $headers -Body $body -ContentType "application/json"
        
        $replyContent = $response.choices[0].message.content

        # Extract JSON from response
        if ($replyContent -match '\{[\s\S]*\}') {
            $decisionJson = $matches[0] | ConvertFrom-Json
            # Ensure job_id matches
            $decisionJson.job_id = $jobJson.job_id
            $decisionJson | ConvertTo-Json -Compress | Set-Content $decisionPath -Encoding utf8
            $cutCount = ($decisionJson.decisions | Where-Object { $_.decision -eq "cut" }).Count
            $keepCount = ($decisionJson.decisions | Where-Object { $_.decision -eq "keep" }).Count
            Write-Output "  DONE $($job.Name) (cut=$cutCount keep=$keepCount)"
        } else {
            Write-Error "  FAIL $($job.Name) - no JSON in response"
        }

        $processed++
    }
    catch {
        Write-Error "  ERROR $($job.Name): $_"
    }
}

Write-Output "[$BatchId] Completed: $processed/$total"