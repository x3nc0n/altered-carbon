[CmdletBinding(SupportsShouldProcess)]
param(
    [ValidateSet('Machine', 'User')][string] $Scope = 'User',
    [switch] $Configure
)

function Read-1ESConfigText {
    param([string] $Path)
    if (Test-Path -LiteralPath $Path -PathType Leaf) {
        if ((Get-Item -LiteralPath $Path -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Linked configuration files require a manual merge.' }
        return [IO.File]::ReadAllText($Path)
    }
    if (Test-Path -LiteralPath $Path) { throw 'Configuration path is not a regular file.' }
    return ''
}

function Write-1ESConfigText {
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([bool])]
    param([string] $Path, [AllowEmptyString()][string] $Content)

    if (-not [IO.Path]::IsPathRooted($Path)) { throw 'Configuration selections must be absolute, non-repository paths.' }
    $ancestor = [IO.DirectoryInfo]::new([IO.Path]::GetDirectoryName([IO.Path]::GetFullPath($Path)))
    while ($null -ne $ancestor) {
        if ($ancestor.Exists -and ($ancestor.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            if (-not $ancestor.PSObject.Methods['ResolveLinkTarget']) { throw 'Linked configuration directories require a manual merge on this runtime.' }
            $ancestor = $ancestor.ResolveLinkTarget($true)
            if ($null -eq $ancestor) { throw 'Could not resolve the configuration directory safely.' }
        }
        if (Test-Path -LiteralPath (Join-Path $ancestor.FullName '.git')) { throw 'Refusing to modify repository-local package configuration.' }
        $ancestor = $ancestor.Parent
    }
    $exists = Test-Path -LiteralPath $Path -PathType Leaf
    if ($exists -and (Read-1ESConfigText $Path) -ceq $Content) { return $false }
    if (-not $PSCmdlet.ShouldProcess($Path, 'Atomically update package-feed configuration; back up existing file')) { return $false }
    $directory = Split-Path -Parent $Path
    $null = [IO.Directory]::CreateDirectory($directory)
    $temporary = Join-Path $directory ('.1es-' + [guid]::NewGuid().ToString('N') + '.tmp')
    try {
        $empty = [IO.File]::Open($temporary, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
        $empty.Dispose()
        if ($env:OS -eq 'Windows_NT') {
            if ($exists) { Set-Acl -LiteralPath $temporary -AclObject (Get-Acl -LiteralPath $Path) -ErrorAction Stop }
        } else {
            & chmod 600 $temporary
            if ($LASTEXITCODE -ne 0) { throw 'Could not protect the staged configuration.' }
        }
        $stream = [IO.File]::Open($temporary, [IO.FileMode]::Open, [IO.FileAccess]::Write, [IO.FileShare]::None)
        try {
            $bytes = [Text.UTF8Encoding]::new($false).GetBytes($Content)
            $stream.Write($bytes, 0, $bytes.Length)
            $stream.Flush()
        } finally { $stream.Dispose() }
        if ($exists) {
            $backup = $Path + '.1es-backup-' + [guid]::NewGuid().ToString('N')
            [IO.File]::Replace($temporary, $Path, $backup)
            if ($env:OS -ne 'Windows_NT') {
                & chmod 600 $backup
                if ($LASTEXITCODE -ne 0) { throw 'Could not protect the configuration backup.' }
            }
        } else {
            [IO.File]::Move($temporary, $Path)
        }
        if ($env:OS -ne 'Windows_NT') {
            & chmod 600 $Path
            if ($LASTEXITCODE -ne 0) { throw 'Could not protect the published configuration.' }
        }
    } finally {
        if (Test-Path -LiteralPath $temporary) { Remove-Item -LiteralPath $temporary -Force -ErrorAction Stop }
    }
    return $true
}

function Set-1ESTextValue {
    param(
        [AllowEmptyString()][string] $Content,
        [string] $Section = '',
        [string] $Key,
        [string] $Value,
        [ValidateSet('Ini', 'Toml', 'Yaml', 'Yarn')][string] $Format = 'Ini'
    )

    # Refuse syntax that needs a full parser rather than risking unrelated settings.
    if ($Format -eq 'Toml' -and ($Content.Contains('"""') -or $Content.Contains("'''"))) {
        throw 'Multiline TOML strings require a manual configuration merge.'
    }
    if ($Format -eq 'Yaml' -and $Content -match '(?m)^(?:---|\.\.\.|[\{\[])') {
        throw 'Flow-style or multi-document YAML requires a manual configuration merge.'
    }
    $newline = if ($Content.Contains("`r`n")) { "`r`n" } else { "`n" }
    $lines = [Collections.Generic.List[string]]::new()
    foreach ($line in ($Content -split '\r?\n')) { $lines.Add($line) }
    $currentSection = ''
    $sectionStart = -1
    $sectionEnd = $lines.Count
    $matchesAt = [Collections.Generic.List[int]]::new()
    $sectionCount = 0
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($lines[$i] -match '^\s*(\[\[?)([^\]]+)\]\]?\s*(?:[#;].*)?$') {
            if ($currentSection -ceq $Section -and $sectionStart -ge 0 -and $sectionEnd -eq $lines.Count) { $sectionEnd = $i }
            $currentSection = $Matches[2].Trim()
            if ($Format -eq 'Toml') { $currentSection = $currentSection -replace '["'']', '' }
            if ($Matches[1] -eq '[[') { $currentSection = '@array:' + $currentSection }
            if ($currentSection -ceq $Section) { $sectionStart = $i; $sectionCount++ }
        } elseif (($currentSection -ceq $Section) -or ($Format -in @('Yaml', 'Yarn'))) {
            $pattern = if ($Format -eq 'Yaml') {
                '^["'']?' + [regex]::Escape($Key) + '["'']?\s*:'
            } elseif ($Format -eq 'Yarn') {
                '^\s*["'']?' + [regex]::Escape($Key) + '["'']?\s+'
            } else {
                '^\s*["'']?' + [regex]::Escape($Key) + '["'']?\s*='
            }
            $options = if ($Format -eq 'Ini') { [Text.RegularExpressions.RegexOptions]::IgnoreCase } else { [Text.RegularExpressions.RegexOptions]::None }
            if ([regex]::IsMatch($lines[$i], $pattern, $options)) { $matchesAt.Add($i) }
        }
    }
    if ($Format -eq 'Toml' -and $Section -and $Content -match ('(?m)^\s*' + [regex]::Escape(($Section -split '\.')[0]) + '\s*[.=]')) {
        throw 'Dotted keys or inline TOML tables require a manual configuration merge.'
    }
    if ($Format -ne 'Ini' -and ($matchesAt.Count -gt 1 -or $sectionCount -gt 1)) {
        throw 'Duplicate configuration keys or tables require a manual configuration merge.'
    }
    $replacement = switch ($Format) {
        'Yaml' { $Key + ': "' + $Value + '"' }
        'Yarn' { $Key + ' "' + $Value + '"' }
        'Toml' { $Key + ' = "' + $Value + '"' }
        default { $Key + ' = ' + $Value }
    }
    if ($matchesAt.Count -gt 0) {
        if ($Format -eq 'Yaml' -and $lines[$matchesAt[0]] -match ':\s*[!&*>|{\[]') {
            throw 'Structured or anchored YAML values require a manual configuration merge.'
        }
        if ($Format -eq 'Toml' -and $lines[$matchesAt[0]] -match '=\s*[\{\[]') {
            throw 'An existing structured TOML value requires a manual configuration merge.'
        }
        $lines[$matchesAt[0]] = $replacement
        for ($i = $matchesAt.Count - 1; $i -ge 1; $i--) { $lines.RemoveAt($matchesAt[$i]) }
    } elseif ($Section -and $sectionStart -lt 0) {
        if ($lines[$lines.Count - 1] -ne '') { $lines.Add('') }
        $lines.Add('[' + $Section + ']')
        $lines.Add($replacement)
    } else {
        $insertAt = if ($Section) { $sectionEnd } else { 0 }
        $lines.Insert($insertAt, $replacement)
    }
    return ($lines -join $newline).TrimEnd("`r", "`n") + $newline
}

function Test-1ESPublicSource {
    param([string] $Value, [ValidateSet('Python', 'NuGet')][string] $Ecosystem)
    $uri = $null
    if (-not [uri]::TryCreate($Value.Trim().Trim('"', "'"), [UriKind]::Absolute, [ref] $uri)) { return $false }
    if ($Ecosystem -eq 'Python') { return $uri.Host -in @('pypi.org', 'pypi.python.org', 'files.pythonhosted.org') }
    return $uri.Host -in @('nuget.org', 'www.nuget.org', 'api.nuget.org')
}

function Get-1ESTomlString {
    param([string] $Content, [string] $Section, [string] $Key)
    if ($Content.Contains('"""') -or $Content.Contains("'''")) { throw 'Multiline TOML requires a manual merge.' }
    $currentSection = ''
    foreach ($line in ($Content -split '\r?\n')) {
        if ($line -match '^[ \t]*\[([^\[\]]+)\][ \t]*(?:#.*)?$') {
            $currentSection = $Matches[1].Trim() -replace '["'']', ''
        } elseif ($line -match '^[ \t]*\[\[') {
            $currentSection = '@array'
        } elseif ($currentSection -ceq $Section -and $line -cmatch ('^[ \t]*["'']?' + [regex]::Escape($Key) + '["'']?[ \t]*=[ \t]*["'']([^"'']*)["''][ \t]*(?:#.*)?$')) {
            return $Matches[1]
        }
    }
    return $null
}

function Update-1ESPythonIni {
    param([AllowEmptyString()][string] $Content)
    $proxy = 'https://packagefeedproxy.microsoft.io/pypi/simple/'
    $section = ''
    $key = ''
    $hasGlobalIndex = $false
    $lines = foreach ($line in ($Content -split '\r?\n')) {
        if ($line -match '^\s*\[([^\]]+)\]') { $section = $Matches[1]; $key = '' }
        if ($line -match '^\s*(index-url|extra-index-url)\s*=\s*(.*)$') {
            $key = $Matches[1]
            if ($section -eq 'global' -and $key -eq 'index-url') { $hasGlobalIndex = $true }
        } elseif ($line -match '^\S|^\s*[^#;\s][^=]*=') { $key = '' }
        if ($key -in @('index-url', 'extra-index-url') -and $line -notmatch '^\s*[#;]') {
            [regex]::Replace($line, 'https?://[^\s''"<>]+', {
                param($match)
                if (Test-1ESPublicSource -Value $match.Value -Ecosystem Python) { $proxy } else { $match.Value }
            })
        } else { $line }
    }
    $newline = if ($Content.Contains("`r`n")) { "`r`n" } else { "`n" }
    $updated = $lines -join $newline
    if (-not $hasGlobalIndex) { $updated = Set-1ESTextValue -Content $updated -Section global -Key index-url -Value $proxy }
    return $updated
}

function Update-1ESUvConfig {
    param([AllowEmptyString()][string] $Content)
    $proxy = 'https://packagefeedproxy.microsoft.io/pypi/simple/'
    if ($Content.Contains('"""') -or $Content.Contains("'''")) { throw 'Multiline TOML requires a manual uv configuration merge.' }
    if ($Content -match '(?m)^[ \t]*index[ \t]*=') { throw 'Inline uv index arrays require a manual configuration merge.' }
    $pipIndex = Get-1ESTomlString -Content $Content -Section pip -Key index-url
    if ($pipIndex -and (Test-1ESPublicSource $pipIndex Python)) {
        $Content = Set-1ESTextValue -Content $Content -Section pip -Key index-url -Value $proxy -Format Toml
    }
    $defaults = @([regex]::Matches($Content, '(?m)^\s*default\s*=\s*true\s*(?:#.*)?$'))
    if ($defaults.Count -gt 1) { throw 'Multiple uv default indexes require a manual merge.' }
    if ($defaults.Count -eq 1) {
        $tables = @([regex]::Matches($Content, '(?ms)^\s*\[\[index\]\][^\r\n]*\r?\n.*?(?=^\s*\[|\z)'))
        $defaultTables = @($tables | Where-Object { $_.Value -match '(?m)^\s*default\s*=\s*true\s*(?:#.*)?$' })
        if ($defaultTables.Count -ne 1) { throw 'Unsupported uv default-index table; existing settings preserved.' }
        $table = $defaultTables[0]
        $url = [regex]::Match($table.Value, '(?m)^\s*url\s*=\s*["'']([^"'']+)["'']\s*(?:#.*)?$')
        if (-not $url.Success) { throw 'The uv default index requires a manual merge.' }
        if (-not (Test-1ESPublicSource -Value $url.Groups[1].Value -Ecosystem Python) -and $url.Groups[1].Value.TrimEnd('/') -ne $proxy.TrimEnd('/')) {
            Write-Warning 'uv: approved/private default index preserved; review its upstream configuration.'
            return $Content
        }
        $updated = $Content.Remove($table.Index + $url.Index, $url.Length).Insert($table.Index + $url.Index, 'url = "' + $proxy + '"')
        if ($updated -match '(?m)^\s*index-url\s*=') { throw 'uv has both legacy and modern index settings; merge them manually.' }
        return $updated
    }
    $existing = Get-1ESTomlString -Content $Content -Section '' -Key index-url
    if ($existing -and -not (Test-1ESPublicSource -Value $existing -Ecosystem Python) -and $existing.TrimEnd('/') -ne $proxy.TrimEnd('/')) {
        Write-Warning 'uv: private default index preserved; review its upstream configuration.'
        return $Content
    }
    # This legacy spelling is supported by old and current uv, including the pip interface.
    return Set-1ESTextValue -Content $Content -Key index-url -Value $proxy -Format Toml
}

function Update-1ESCargoConfig {
    param([AllowEmptyString()][string] $Content)
    $proxy = 'sparse+https://packagefeedproxy.microsoft.io/cargo/index/'
    $replacement = Get-1ESTomlString -Content $Content -Section source.crates-io -Key replace-with
    if ($replacement) {
        $registry = Get-1ESTomlString -Content $Content -Section ('source.' + $replacement) -Key registry
        if ($registry -ceq $proxy) { return $Content }
        Write-Warning 'Cargo: existing source replacement preserved; verify that its private upstream is approved.'
        return $Content
    }
    foreach ($table in @([regex]::Matches($Content, '(?m)^[ \t]*\[source\.["'']?([A-Za-z0-9_-]+)["'']?\]'))) {
        $existingName = $table.Groups[1].Value
        if ((Get-1ESTomlString -Content $Content -Section ('source.' + $existingName) -Key registry) -ceq $proxy) {
            return Set-1ESTextValue -Content $Content -Section source.crates-io -Key replace-with -Value $existingName -Format Toml
        }
    }
    $name = 'azure'
    $suffix = 0
    while ($Content -match ('(?m)^\s*\[(?:source|registries)\.["'']?' + [regex]::Escape($name) + '["'']?\]')) {
        $suffix++
        $name = 'microsoft-1es-' + $suffix
    }
    $Content = Set-1ESTextValue -Content $Content -Section 'source.crates-io' -Key replace-with -Value $name -Format Toml
    $Content = Set-1ESTextValue -Content $Content -Section ('source.' + $name) -Key registry -Value $proxy -Format Toml
    return Set-1ESTextValue -Content $Content -Section ('registries.' + $name) -Key index -Value $proxy -Format Toml
}

function Update-1ESNuGetConfig {
    param([AllowEmptyString()][string] $Content, [string[]] $InheritedFiles = @())
    $proxy = 'https://packagefeedproxy.microsoft.io/nuget/v3/index.json'
    $document = [xml]::new()
    $document.PreserveWhitespace = $true
    $document.XmlResolver = $null
    if ($Content) { $document.LoadXml($Content) } else { $document.LoadXml('<configuration />') }
    if ($document.DocumentElement.Name -cne 'configuration') { throw 'Invalid NuGet configuration root.' }
    $sources = $document.SelectSingleNode('/configuration/packageSources')
    if (-not $sources) { $sources = $document.DocumentElement.AppendChild($document.CreateElement('packageSources')) }
    $allSources = @($sources.SelectNodes('add'))
    $inheritedDocuments = @()
    foreach ($file in $InheritedFiles) {
        if (-not (Test-Path -LiteralPath $file -PathType Leaf)) { continue }
        $inherited = [xml]::new()
        $inherited.XmlResolver = $null
        $inherited.LoadXml([IO.File]::ReadAllText($file))
        $allSources += @($inherited.SelectNodes('/configuration/packageSources/add'))
        $inheritedDocuments += $inherited
    }
    $effective = [Collections.Generic.Dictionary[string,string]]::new([StringComparer]::Ordinal)
    foreach ($configuration in @($inheritedDocuments) + @($document)) {
        foreach ($node in @($configuration.SelectNodes('/configuration/packageSources/*'))) {
            if ($node.Name -ceq 'clear') { $effective.Clear() }
            if ($node.Name -ceq 'add') { $effective[$node.GetAttribute('key')] = $node.GetAttribute('value') }
        }
    }
    $publicKeys = @($effective.Keys | Where-Object { Test-1ESPublicSource -Value $effective[$_] -Ecosystem NuGet })
    if (-not $effective.ContainsKey('nuget.org')) { $publicKeys += 'nuget.org' }
    $proxySource = @($sources.SelectNodes('add') | Where-Object { $_.GetAttribute('value').TrimEnd('/') -ceq $proxy }) | Select-Object -First 1
    if (-not $proxySource) {
        $name = @($effective.Keys | Where-Object { $effective[$_].TrimEnd('/') -ceq $proxy } | Sort-Object) | Select-Object -First 1
        if (-not $name) {
            $name = 'Microsoft.PackageFeedProxy'
            $suffix = 0
            while (@($allSources | Where-Object { $_.GetAttribute('key') -ceq $name }).Count -gt 0) { $suffix++; $name = 'Microsoft.PackageFeedProxy.' + $suffix }
        }
        $proxySource = $sources.AppendChild($document.CreateElement('add'))
        $proxySource.SetAttribute('key', $name)
        $proxySource.SetAttribute('value', $proxy)
    }
    $proxySource.SetAttribute('protocolVersion', '3')
    $null = $sources.AppendChild($proxySource)
    $disabled = $document.SelectSingleNode('/configuration/disabledPackageSources')
    if (-not $disabled) { $disabled = $document.DocumentElement.AppendChild($document.CreateElement('disabledPackageSources')) }
    foreach ($key in @($publicKeys + $proxySource.GetAttribute('key') | Select-Object -Unique)) {
        $entries = @($disabled.SelectNodes('add') | Where-Object { $_.GetAttribute('key') -ceq $key })
        if ($entries.Count -gt 1) { throw 'Duplicate NuGet source-disable keys require a manual merge.' }
        $entry = if ($entries.Count) { $entries[0] } else { $disabled.AppendChild($document.CreateElement('add')) }
        $entry.SetAttribute('key', $key)
        $entry.SetAttribute('value', $(if ($key -ceq $proxySource.GetAttribute('key')) { 'false' } else { 'true' }))
        $null = $disabled.AppendChild($entry)
    }
    $mappingNodes = @()
    foreach ($configuration in @($inheritedDocuments) + @($document)) {
        foreach ($node in @($configuration.SelectNodes('/configuration/packageSourceMapping/*'))) {
            if ($node.Name -ceq 'clear') { $mappingNodes = @() }
            if ($node.Name -ceq 'packageSource') { $mappingNodes += $node }
        }
    }
    $patterns = @($mappingNodes | Where-Object { $_.GetAttribute('key') -cin $publicKeys } | ForEach-Object { $_.SelectNodes('package') } | ForEach-Object { $_.GetAttribute('pattern') } | Select-Object -Unique)
    if ($patterns.Count) {
        $mapping = $document.SelectSingleNode('/configuration/packageSourceMapping')
        if (-not $mapping) { $mapping = $document.DocumentElement.AppendChild($document.CreateElement('packageSourceMapping')) }
        $target = @($mapping.SelectNodes('packageSource') | Where-Object { $_.GetAttribute('key') -ceq $proxySource.GetAttribute('key') }) | Select-Object -First 1
        if (-not $target) { $target = $mapping.AppendChild($document.CreateElement('packageSource')); $target.SetAttribute('key', $proxySource.GetAttribute('key')) }
        $null = $mapping.AppendChild($target)
        foreach ($pattern in $patterns) {
            if (@($target.SelectNodes('package') | Where-Object { $_.GetAttribute('pattern') -ceq $pattern }).Count -eq 0) {
                $entry = $target.AppendChild($document.CreateElement('package'))
                $entry.SetAttribute('pattern', $pattern)
            }
        }
    } elseif ($mappingNodes.Count -and -not @($mappingNodes | Where-Object { $_.GetAttribute('key') -ceq $proxySource.GetAttribute('key') }).Count) {
        Write-Warning 'NuGet: private package-source mappings preserved; assign approved public package patterns to the proxy before restoring.'
    }
    foreach ($audit in @($document.SelectNodes('/configuration/auditSources/add'))) {
        if (Test-1ESPublicSource -Value $audit.GetAttribute('value') -Ecosystem NuGet) { $audit.SetAttribute('value', $proxy); $audit.SetAttribute('protocolVersion', '3') }
    }
    return $document.OuterXml
}

function Set-1ESEnvironmentValue {
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([bool])]
    param([string] $Name, [string] $Value, [ValidateSet('Machine', 'User')][string] $Target)
    if ([Environment]::GetEnvironmentVariable($Name, $Target) -ceq $Value) {
        if ($PSCmdlet.ShouldProcess($Name, 'Refresh current-process package-feed selection')) { [Environment]::SetEnvironmentVariable($Name, $Value, 'Process') }
        return $false
    }
    if ($PSCmdlet.ShouldProcess($Name, 'Persist package-feed selection and refresh current process')) {
        [Environment]::SetEnvironmentVariable($Name, $Value, $Target)
        [Environment]::SetEnvironmentVariable($Name, $Value, 'Process')
        return $true
    }
    return $false
}

function Invoke-1ESConfigurationStep {
    param([string] $Name, [string] $Client, [scriptblock] $Action)
    try {
        $changes = @(& $Action 3>&1)
        $warnings = @($changes | Where-Object { $_ -is [Management.Automation.WarningRecord] })
        foreach ($warning in $warnings) { Write-Warning $warning.Message }
        $available = [bool](Get-Command $Client -ErrorAction SilentlyContinue)
        $status = if ($WhatIfPreference) { 'WhatIf' } elseif ($warnings.Count) { 'Needs review' } elseif ($changes -contains $true) { 'Applied' } else { 'Already correct' }
        $availability = if ($available) { 'Installed' } else { 'Not installed; defaults prepared' }
        Write-Host "  1ES $Name : $status ($availability)" -ForegroundColor Green
        $validation = if ($WhatIfPreference) { 'Not performed (WhatIf)' } elseif ($available) { 'Files prepared; inspect with client' } else { 'Not installed; defaults prepared' }
        return [pscustomobject]@{ Client = $Name; Status = $status; Availability = $availability; Validation = $validation }
    } catch {
        # Native parser errors can contain credentials. Never include their text in logs.
        Write-Warning "1ES $Name configuration failed. Existing settings were preserved or backed up. Review this client's native configuration and retry."
        Write-Verbose ("Failure category: " + $_.Exception.GetType().Name)
        return [pscustomobject]@{ Client = $Name; Status = 'Failed'; Availability = 'Not validated'; Validation = 'Configuration failed' }
    }
}

function Get-1ESNativeSetting {
    param([string] $Command, [string[]] $Arguments)
    $inspectionEnvironment = @{ COREPACK_ENABLE_NETWORK = '0' }
    if ($Command -eq 'dotnet') {
        $inspectionEnvironment.DOTNET_SKIP_FIRST_TIME_EXPERIENCE = '1'
        $inspectionEnvironment.DOTNET_CLI_TELEMETRY_OPTOUT = '1'
        $inspectionEnvironment.DOTNET_GENERATE_ASPNET_CERTIFICATE = 'false'
        $inspectionEnvironment.DOTNET_NOLOGO = '1'
        $inspectionEnvironment.DOTNET_CLI_UI_LANGUAGE = 'en-US'
    }
    $previous = @{}
    try {
        foreach ($name in $inspectionEnvironment.Keys) {
            $previous[$name] = [Environment]::GetEnvironmentVariable($name, 'Process')
            [Environment]::SetEnvironmentVariable($name, $inspectionEnvironment[$name], 'Process')
        }
        $global:LASTEXITCODE = 0
        $output = & $Command @Arguments 2>$null
        if ($LASTEXITCODE -ne 0) { throw 'Native configuration inspection failed.' }
        return ($output | Out-String).Trim()
    } finally {
        foreach ($name in $previous.Keys) {
            if ($null -eq $previous[$name]) { [Environment]::SetEnvironmentVariable($name, [NullString]::Value, 'Process') }
            else { [Environment]::SetEnvironmentVariable($name, $previous[$name], 'Process') }
        }
    }
}

function Test-1ESNativeConfiguration {
    param([string] $Name, [string] $Command, [string[]] $Arguments, [string] $Expected, [switch] $NuGet)
    if (-not (Get-Command $Command -ErrorAction SilentlyContinue)) { return 'Client not installed' }
    try {
        $current = Get-1ESNativeSetting -Command $Command -Arguments $Arguments
        $matchesExpected = if ($NuGet) {
            # Disabled sources can still appear in the listing; only inspect enabled blocks.
            $enabled = [regex]::Matches($current, '(?m)^\s*\d+\..*\[(?:Enabled|enabled)\]\s*\r?\n\s*(\S+)')
            @($enabled | Where-Object { Test-1ESPublicSource $_.Groups[1].Value NuGet }).Count -eq 0 -and
                @($enabled | Where-Object { $_.Groups[1].Value.TrimEnd('/') -ceq $Expected.TrimEnd('/') }).Count -gt 0
        } else { $current.Trim().Trim('"', "'").TrimEnd('/') -ceq $Expected.TrimEnd('/') }
        if (-not $matchesExpected) {
            Write-Warning "1ES $Name effective configuration differs from the managed default. Review environment, user/project settings, source mappings, and explicit private sources; no overrides were deleted."
            return 'Overridden / review required'
        }
        return 'Effective setting verified'
    } catch {
        Write-Warning "1ES $Name native inspection unavailable. Check the installed version or an unprovisioned Corepack shim; configuration files were prepared without downloading a client."
        return 'Native inspection unavailable'
    }
}

function Set-1ESPackageFeedProxyConfiguration {
    [CmdletBinding(SupportsShouldProcess)]
    param([ValidateSet('Machine', 'User')][string] $Scope = 'User')

    $windows = $env:OS -eq 'Windows_NT'
    if ($Scope -eq 'Machine' -and -not $windows) { throw 'macOS bootstrap configures current-user feeds without changing system policy.' }
    $homeDirectory = if ($windows) { $env:USERPROFILE } else { $HOME }
    if (-not $homeDirectory -or ($windows -and $homeDirectory -match '(?i)[\\/]system32[\\/]config[\\/]systemprofile$|[\\/]ServiceProfiles[\\/]')) {
        throw 'Run setup under the intended interactive user, not SYSTEM or a service account.'
    }
    $npm = 'https://packagefeedproxy.microsoft.io/npm/'
    $python = 'https://packagefeedproxy.microsoft.io/pypi/simple/'
    $xdg = if ($env:XDG_CONFIG_HOME) { $env:XDG_CONFIG_HOME } else { Join-Path $homeDirectory '.config' }
    $results = [Collections.Generic.List[object]]::new()

    $results.Add((Invoke-1ESConfigurationStep -Name npm -Client npm -Action {
        if ($Scope -eq 'Machine') {
            $paths = @(@($env:NPM_CONFIG_GLOBALCONFIG, $env:npm_config_globalconfig, [Environment]::GetEnvironmentVariable('NPM_CONFIG_GLOBALCONFIG', 'Machine')) | Where-Object { $_ })
            if (Get-Command npm -ErrorAction SilentlyContinue) { $paths += Get-1ESNativeSetting npm @('config', 'get', 'globalconfig') }
            if (-not $paths) {
                $candidates = @()
                if ($env:NPM_CONFIG_PREFIX) { $candidates += Join-Path $env:NPM_CONFIG_PREFIX 'etc/npmrc' }
                if ($env:APPDATA) { $candidates += Join-Path $env:APPDATA 'npm/etc/npmrc' }
                $paths = @($candidates | Where-Object { Test-Path -LiteralPath $_ -PathType Leaf })
                if ($paths.Count) { Set-1ESEnvironmentValue -Name NPM_CONFIG_GLOBALCONFIG -Value $paths[0] -Target Machine }
            }
            if (-not $paths) {
                $paths = @(Join-Path $env:ProgramData 'Microsoft/PackageFeedProxy/npmrc')
                Set-1ESEnvironmentValue -Name NPM_CONFIG_GLOBALCONFIG -Value $paths[0] -Target Machine
            }
        } else {
            $paths = @($(if ($env:NPM_CONFIG_USERCONFIG) { $env:NPM_CONFIG_USERCONFIG } elseif ($env:npm_config_userconfig) { $env:npm_config_userconfig } else { Join-Path $homeDirectory '.npmrc' }))
        }
        foreach ($path in @($paths | Select-Object -Unique)) {
            $text = Read-1ESConfigText $path
            Write-1ESConfigText -Path $path -Content (Set-1ESTextValue -Content $text -Key registry -Value $npm)
        }
    }))

    if ($Scope -eq 'Machine') {
        $results.Add((Invoke-1ESConfigurationStep -Name Corepack -Client corepack -Action {
            Set-1ESEnvironmentValue -Name COREPACK_NPM_REGISTRY -Value $npm -Target Machine
        }))
    } else {
        $results.Add((Invoke-1ESConfigurationStep -Name pnpm -Client pnpm -Action {
            $pnpmRoot = if ($env:PNPM_CONFIG_HOME) { $env:PNPM_CONFIG_HOME } elseif ($env:XDG_CONFIG_HOME) { Join-Path $xdg pnpm } elseif ($windows) { Join-Path $env:LOCALAPPDATA 'pnpm/config' } else { Join-Path $homeDirectory 'Library/Preferences/pnpm' }
            foreach ($file in @('rc', 'auth.ini')) {
                $path = Join-Path $pnpmRoot $file
                Write-1ESConfigText -Path $path -Content (Set-1ESTextValue -Content (Read-1ESConfigText $path) -Key registry -Value $npm)
            }
            if (Get-Command pnpm -ErrorAction SilentlyContinue) {
                $version = $null
                try { $version = Get-1ESNativeSetting pnpm @('--version') } catch {
                    Write-Warning 'pnpm: native configuration unavailable; defaults prepared without downloading a Corepack-managed client.'
                }
                if ($version) {
                    $current = Get-1ESNativeSetting pnpm @('config', 'get', 'registry', '--global')
                    if ($current.TrimEnd('/') -ne $npm.TrimEnd('/') -and $PSCmdlet.ShouldProcess('pnpm user configuration', 'Set default registry using the installed pnpm version')) {
                        $backupFiles = @('rc', 'config.yaml', 'auth.ini' | ForEach-Object { Join-Path $pnpmRoot $_ })
                        $selected = Get-1ESNativeSetting pnpm @('config', 'get', 'globalconfig', '--global')
                        if ($selected -and [IO.Path]::IsPathRooted($selected)) { $backupFiles += $selected }
                        foreach ($existing in @($backupFiles | Select-Object -Unique)) {
                            if (Test-Path -LiteralPath $existing -PathType Leaf) {
                                $null = Write-1ESConfigText -Path ($existing + '.1es-backup-' + [guid]::NewGuid().ToString('N')) -Content (Read-1ESConfigText $existing)
                            }
                        }
                        $null = Get-1ESNativeSetting pnpm @('config', 'set', 'registry', $npm, '--global')
                        $true
                    }
                }
            }
        }))
        foreach ($entry in @(
            @{ Name = 'Yarn Classic'; File = '.yarnrc'; Key = 'registry'; Format = 'Yarn' },
            @{ Name = 'Yarn Modern'; File = '.yarnrc.yml'; Key = 'npmRegistryServer'; Format = 'Yaml' }
        )) {
            $results.Add((Invoke-1ESConfigurationStep -Name $entry.Name -Client yarn -Action {
                $path = Join-Path $homeDirectory $entry.File
                Write-1ESConfigText -Path $path -Content (Set-1ESTextValue -Content (Read-1ESConfigText $path) -Key $entry.Key -Value $npm -Format $entry.Format)
            }))
        }
        $results.Add((Invoke-1ESConfigurationStep -Name Bun -Client bun -Action {
            $bunRoot = if ($env:XDG_CONFIG_HOME -and [IO.Path]::IsPathRooted($env:XDG_CONFIG_HOME)) { $env:XDG_CONFIG_HOME } else { $homeDirectory }
            $path = Join-Path $bunRoot '.bunfig.toml'
            Write-1ESConfigText -Path $path -Content (Set-1ESTextValue -Content (Read-1ESConfigText $path) -Section install -Key registry -Value $npm -Format Toml)
        }))
        if (-not $windows) {
            $results.Add((Invoke-1ESConfigurationStep -Name Corepack -Client corepack -Action {
                $path = Join-Path $homeDirectory '.zshenv'
                $text = Read-1ESConfigText $path
                $line = 'export COREPACK_NPM_REGISTRY="' + $npm + '"'
                $pattern = '(?m)^export COREPACK_NPM_REGISTRY=.*$'
                if ($text -match $pattern) { $text = [regex]::Replace($text, $pattern, $line) } else { $text = $text.TrimEnd("`r", "`n") + "`n" + $line + "`n" }
                Write-1ESConfigText -Path $path -Content $text
                $path = Join-Path $xdg 'powershell/profile.ps1'
                $text = Read-1ESConfigText $path
                $line = '$env:COREPACK_NPM_REGISTRY = "' + $npm + '"'
                $pattern = '(?m)^\$env:COREPACK_NPM_REGISTRY\s*=.*$'
                if ($text -match $pattern) { $text = [regex]::Replace($text, $pattern, $line) } else { $text = $text.TrimEnd("`r", "`n") + "`n" + $line + "`n" }
                Write-1ESConfigText -Path $path -Content $text
                if ($PSCmdlet.ShouldProcess('COREPACK_NPM_REGISTRY', 'Refresh current-process registry')) { $env:COREPACK_NPM_REGISTRY = $npm }
            }))
        } else {
            $results.Add((Invoke-1ESConfigurationStep -Name Corepack -Client corepack -Action {
                Set-1ESEnvironmentValue -Name COREPACK_NPM_REGISTRY -Value $npm -Target User
            }))
        }
    }

    $results.Add((Invoke-1ESConfigurationStep -Name 'pip / pipx' -Client pip -Action {
        $paths = if ($windows -and $Scope -eq 'Machine') { @(Join-Path $env:ProgramData 'pip/pip.ini') } elseif ($windows) {
            @((Join-Path $env:APPDATA 'pip/pip.ini'), (Join-Path $homeDirectory 'pip/pip.ini') | Select-Object -Unique)
        } else {
            @((Join-Path $xdg 'pip/pip.conf'), (Join-Path $homeDirectory '.pip/pip.conf'), (Join-Path $homeDirectory 'Library/Application Support/pip/pip.conf'))
        }
        foreach ($path in $paths) {
            if ($path -ne @($paths)[0] -and -not (Test-Path -LiteralPath $path)) { continue }
            Write-1ESConfigText -Path $path -Content (Update-1ESPythonIni (Read-1ESConfigText $path))
        }
    }))
    $results.Add((Invoke-1ESConfigurationStep -Name uv -Client uv -Action {
        $path = if ($windows -and $Scope -eq 'Machine') { Join-Path $env:ProgramData 'uv/uv.toml' } elseif ($windows) { Join-Path $env:APPDATA 'uv/uv.toml' } else { Join-Path $xdg 'uv/uv.toml' }
        Write-1ESConfigText -Path $path -Content (Update-1ESUvConfig (Read-1ESConfigText $path))
        if ($env:UV_DEFAULT_INDEX -or $env:UV_INDEX_URL -or $env:UV_INDEX -or $env:UV_EXTRA_INDEX_URL -or $env:UV_CONFIG_FILE -or $env:UV_NO_CONFIG) {
            Write-Warning 'uv: explicit environment settings can override the prepared index; review them without removing approved private sources.'
        }
    }))
    $results.Add((Invoke-1ESConfigurationStep -Name PDM -Client pdm -Action {
        $path = if ($windows -and $Scope -eq 'Machine') { Join-Path $env:ProgramData 'pdm/pdm/config.toml' } elseif ($windows) { Join-Path $env:LOCALAPPDATA 'pdm/pdm/config.toml' } else { Join-Path $homeDirectory 'Library/Application Support/pdm/config.toml' }
        $text = Read-1ESConfigText $path
        $existing = Get-1ESTomlString -Content $text -Section pypi -Key url
        if ($existing -and -not (Test-1ESPublicSource $existing Python) -and $existing.TrimEnd('/') -ne $python.TrimEnd('/')) {
            Write-Warning 'PDM: private default index preserved; verify its approved upstream.'
            $false
        } else {
            Write-1ESConfigText -Path $path -Content (Set-1ESTextValue -Content $text -Section pypi -Key url -Value $python -Format Toml)
        }
    }))
    $results.Add((Invoke-1ESConfigurationStep -Name NuGet -Client dotnet -Action {
        $machineRoot = if ($windows) { Join-Path ${env:ProgramFiles(x86)} 'NuGet/Config' } else { '/Library/Application Support/NuGet/Config' }
        $userRoots = if ($windows) { @(Join-Path $env:APPDATA NuGet) } else { @((Join-Path $homeDirectory '.nuget/NuGet'), (Join-Path $xdg NuGet)) }
        $roots = if ($Scope -eq 'Machine') { @($machineRoot) } else {
            @($machineRoot) + $userRoots + @($userRoots | ForEach-Object { Join-Path $_ config })
        }
        if (-not $windows) { $roots += Join-Path $homeDirectory '.nuget/config' }
        $inherited = @()
        foreach ($root in $roots) {
            if (Test-Path -LiteralPath $root -PathType Container) {
                $inherited += @(Get-ChildItem -LiteralPath $root -File -ErrorAction Stop | Where-Object { $_.Extension -ieq '.config' } | Sort-Object FullName | ForEach-Object FullName)
            }
        }
        $targets = if ($Scope -eq 'Machine') { @(Join-Path $machineRoot '99-Microsoft.PackageFeedProxy.Config') } else { @($userRoots | ForEach-Object { Join-Path $_ NuGet.Config }) }
        foreach ($path in $targets) {
            Write-1ESConfigText -Path $path -Content (Update-1ESNuGetConfig -Content (Read-1ESConfigText $path) -InheritedFiles @($inherited | Where-Object { $_ -ne $path }))
        }
    }))
    if ($Scope -eq 'User') {
        $results.Add((Invoke-1ESConfigurationStep -Name Cargo -Client cargo -Action {
            $cargoRoot = if ($env:CARGO_HOME) { $env:CARGO_HOME } else { Join-Path $homeDirectory '.cargo' }
            $legacy = Join-Path $cargoRoot config
            $path = if (Test-Path -LiteralPath $legacy -PathType Leaf) { $legacy } else { Join-Path $cargoRoot config.toml }
            Write-1ESConfigText -Path $path -Content (Update-1ESCargoConfig (Read-1ESConfigText $path))
        }))
    }
    if (-not $WhatIfPreference) {
        $inspections = @(
            @{ Name = 'npm'; Command = 'npm'; Arguments = @('config', 'get', 'registry'); Expected = $npm },
            @{ Name = 'pnpm'; Command = 'pnpm'; Arguments = @('config', 'get', 'registry'); Expected = $npm },
            @{ Name = 'PDM'; Command = 'pdm'; Arguments = @('config', 'pypi.url'); Expected = $python }
        )
        if (Get-Command yarn -ErrorAction SilentlyContinue) {
            try {
                $yarnVersion = Get-1ESNativeSetting yarn @('--version')
                $key = if ($yarnVersion -match '^1\.') { 'registry' } else { 'npmRegistryServer' }
                $inspections += @{ Name = 'Yarn'; Command = 'yarn'; Arguments = @('config', 'get', $key); Expected = $npm }
            } catch { Write-Warning 'Yarn: native inspection unavailable; both user configuration formats were prepared without downloading a client.' }
        }
        foreach ($inspection in $inspections) {
            $status = Test-1ESNativeConfiguration @inspection
            Write-Host "  1ES $($inspection.Name) validation: $status"
            foreach ($result in @($results | Where-Object { $_.Client -eq $inspection.Name -or ($inspection.Name -eq 'Yarn' -and $_.Client -like 'Yarn *') })) { $result.Validation = $status }
        }
        if (Get-Command dotnet -ErrorAction SilentlyContinue) {
            $status = Test-1ESNativeConfiguration -Name NuGet -Command dotnet -Arguments @('nuget', 'list', 'source', '--format', 'detailed') -Expected 'https://packagefeedproxy.microsoft.io/nuget/v3/index.json' -NuGet
            Write-Host "  1ES NuGet validation: $status"
            foreach ($result in @($results | Where-Object Client -EQ NuGet)) { $result.Validation = $status }
        }
        foreach ($candidate in @('python3', 'python', 'py')) {
            $pythonCommand = Get-Command $candidate -ErrorAction SilentlyContinue
            if (-not $pythonCommand) { continue }
            if ($windows -and $pythonCommand.Source -like '*\Microsoft\WindowsApps\*') { continue }
            try {
                $arguments = if ($candidate -eq 'py') { @('-3', '-m', 'pip', 'config', 'list') } else { @('-m', 'pip', 'config', 'list') }
                $settings = Get-1ESNativeSetting $candidate $arguments
                $public = @([regex]::Matches($settings, 'https?://[^\s''"<>]+') | Where-Object { Test-1ESPublicSource $_.Value Python })
                $status = if ($public.Count) { 'Public Python index override detected; review pip environment and client configuration.' } else { 'No direct public index in pip configuration; private defaults and explicit sources preserved.' }
                Write-Host "  1ES pip validation: $status"
                foreach ($result in @($results | Where-Object Client -EQ 'pip / pipx')) { $result.Availability = 'Installed'; $result.Validation = $status }
            } catch {
                Write-Warning 'pip: native inspection unavailable for the selected Python; defaults are prepared for future installs.'
                foreach ($result in @($results | Where-Object Client -EQ 'pip / pipx')) { $result.Validation = 'Native inspection unavailable' }
            }
            break
        }
        if (Get-Command uv -ErrorAction SilentlyContinue) {
            try {
                $null = Get-1ESNativeSetting uv @('cache', 'dir')
                Write-Host '  1ES uv validation: configuration accepted; no package download performed.'
                foreach ($result in @($results | Where-Object Client -EQ uv)) { $result.Validation = 'Native parser accepted configuration' }
            } catch {
                Write-Warning 'uv: configuration inspection failed. Review installed-version support and higher-precedence settings.'
                foreach ($result in @($results | Where-Object Client -EQ uv)) { $result.Validation = 'Native inspection unavailable' }
            }
        }
    }
    Write-Host '  1ES: Poetry, Pipenv, and Hatch may require project-specific sources. No project files, lockfiles, caches, credential values, or security policies were changed.' -ForegroundColor Yellow
    Write-Host '  1ES: Maven/Gradle, Go, Conda, Chocolatey, WinGet, Homebrew, container registries, and RubyGems were not redirected. Feed network connectivity was not tested.' -ForegroundColor Yellow
    $results | Format-Table Client, Status, Availability, Validation -Wrap | Out-Host
    $failures = @($results | Where-Object Status -EQ Failed)
    if ($failures.Count) { throw ('Required 1ES configuration failed for: ' + (($failures | ForEach-Object Client) -join ', ') + '. Review the per-client failures and retry.') }
    return $results.ToArray()
}

if ($Configure) {
    $ErrorActionPreference = 'Stop'
    $null = Set-1ESPackageFeedProxyConfiguration -Scope $Scope -WhatIf:$WhatIfPreference
}
