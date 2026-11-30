function Get-PcGuiRecommendedRules {
    param([object[]]$CatalogRules)

    $local = Get-PcCatalogBase -Folder LocalApplicationData
    if (!$local) { return }

    $allowed = @{
        ([IO.Path]::Combine($local, 'Temp')) = @{
            Age = 14; Patterns = @('*.tmp', '*.temp'); TopLevelOnly = $false
            Reason = 'Промежуточные файлы приложений из временной папки профиля, созданные и изменённые больше двух недель назад.'
        }
        ([IO.Path]::Combine($local, 'CrashDumps')) = @{
            Age = 30; Patterns = @('*.dmp', '*.dxdmp'); TopLevelOnly = $true
            Reason = 'Старые отчёты о сбоях приложений. Оставь нужные отчёты, если сейчас разбираешь сбой.'
        }
        ([IO.Path]::Combine($local, 'D3DSCache')) = @{
            Age = 30; Patterns = @('*'); TopLevelOnly = $false
            Reason = 'Старые скомпилированные шейдеры. DirectX пересоздаст нужный кэш при запуске игр и программ.'
        }
    }
    if (!$PSBoundParameters.ContainsKey('CatalogRules')) { $CatalogRules = @(Get-PcCleanupRules -Profile Deep) }
    foreach ($rule in $CatalogRules) {
        $source = $allowed[$rule.Root]
        if (!$source -or $rule.MinAgeDays -lt $source.Age -or ($source.TopLevelOnly -and !$rule.TopLevelOnly) -or
            !$rule.Patterns.Count -or @($rule.Patterns | Where-Object { $_ -notin $source.Patterns }).Count) { continue }
        $candidate = $rule.PSObject.Copy()
        $candidate | Add-Member -NotePropertyName Reason -NotePropertyValue $source.Reason -PassThru
        $allowed.Remove($rule.Root)
    }
}

function Invoke-PcGuiRecommendedPlan($Request, [ValidateSet('Quick','Deep')][string]$Mode = 'Quick') {
    $deep = $Mode -eq 'Deep'
    $seconds = if ($deep) { 120 } else { 20 }
    $progress = if ($Request -is [Collections.IDictionary]) { $Request['Progress'] }
                elseif ($Request.PSObject.Properties['Progress']) { $Request.Progress }
    $batches = [Collections.Generic.List[object]]::new()
    $failures = [Collections.Generic.List[object]]::new()
    $scopes = [Collections.Generic.List[string]]::new()
    $sources = [Collections.Generic.List[object]]::new()
    $isPartial = $false
    [long]$checked = 0
    [long]$bytes = 0
    [int]$files = 0

    function Publish-PcRecommendationProgress([string]$Phase, [long]$Seen, [string]$Root, [string]$Message) {
        if ($null -ne $progress) {
            $progress['Latest'] = [pscustomobject]@{ Phase=$Phase; Checked=$Seen; CurrentPath=$Root; Message=$Message }
        }
    }

    $preparing = if ($deep) { 'Ищем известные кэши приложений и временные файлы…' }
        else { 'Ищем папки с временными файлами и кэшами…' }
    Publish-PcRecommendationProgress 'Prepare' 0 '' $preparing
    $catalog = if ($deep) { Get-PcGuiDeepRules -Volumes $Request.Volumes } else { Get-PcGuiRecommendedRules }
    $rulesByDrive = @($catalog | Group-Object { [IO.Path]::GetPathRoot($_.Root) })
    if (!$rulesByDrive.Count) {
        $isPartial = $true
        $failures.Add([pscustomobject]@{ Path='Профиль Windows'; Problem='Не удалось определить поддерживаемые папки профиля.' })
    }
    foreach ($group in $rulesByDrive) {
        $root = $group.Name
        $scopes.Add($root)
        $volume = @($Request.Volumes | Where-Object { $_.Root -eq $root } | Select-Object -First 1)
        if (!$volume.Count -or !$volume[0].CanClean -or !$volume[0].VolumeId -or $root -notmatch '^[A-Z]:\\$') {
            $isPartial = $true
            $failures.Add([pscustomobject]@{ Path=$root; Problem='Диск с папками профиля недоступен для очистки. Нужен локальный несъёмный диск NTFS с доступом на запись.' })
            continue
        }
        $volume = $volume[0]
        $rules = @($group.Group)
        try {
            if ((Get-PcLiveVolumeId $root) -ne $volume.VolumeId) { throw 'Диск изменился. Повтори проверку.' }
            $plan = New-PcCleanupPlan -Volume $volume -Rules $rules -MaxSeconds $seconds -OnProgress {
                param($label, $entries)
                Publish-PcRecommendationProgress 'Scan' ($checked + $entries) $root ('Проверяем {0}…' -f $label)
            }
            if ((Get-PcLiveVolumeId $root) -ne $volume.VolumeId) { throw 'Диск изменился во время проверки. Повтори проверку.' }
            $batches.Add([pscustomobject]@{ Volume=$volume; Plan=$plan; Rules=$rules })
            $files += $plan.Files.Count
            $bytes += $plan.Bytes
            $checked += $plan.Checked
            $ruleMap = Get-PcRuleMap $rules
            foreach ($source in $plan.Sources) {
                $source | Add-Member -NotePropertyName Reason -NotePropertyValue $ruleMap[$source.Id].Reason
                $sources.Add($source)
                if ($source.Skipped -gt 0 -or $source.State -notin @('Готово','Папка отсутствует')) {
                    $isPartial = $true
                    if ($source.State -ne 'Готово') {
                        $failures.Add([pscustomobject]@{ Path=$source.Root; Problem=$source.State })
                    } else {
                        $failures.Add([pscustomobject]@{ Path=$source.Root; Problem=('Пропущено объектов: {0}.' -f $source.Skipped) })
                    }
                }
            }
            if ($plan.IsLimited) {
                $isPartial = $true
                $limit = if ($deep) { 'Достигнут лимит глубокой проверки.' } else { 'Достигнут лимит быстрой проверки.' }
                $failures.Add([pscustomobject]@{ Path=$root; Problem=($limit + ' В список вошли проверенные файлы.') })
            }
        } catch [Management.Automation.PipelineStoppedException] { throw }
        catch {
            $isPartial = $true
            $failures.Add([pscustomobject]@{ Path=$root; Problem=(Get-PcErrorText $_) })
        }
    }
    $complete = if ($deep) { 'Глубокая проверка завершена.' } else { 'Быстрая проверка завершена.' }
    Publish-PcRecommendationProgress 'Done' $checked '' $complete
    [pscustomobject]@{
        Mode=$Mode; Batches=$batches.ToArray(); Files=$files; Bytes=$bytes; Checked=$checked; IsPartial=$isPartial
        Sources=$sources.ToArray(); Failures=$failures.ToArray(); ScopeRoots=$scopes.ToArray()
    }
}
