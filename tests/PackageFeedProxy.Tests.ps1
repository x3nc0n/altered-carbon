BeforeAll {
    . (Join-Path $PSScriptRoot '../package-feed-proxy.ps1')
    $npmProxy = 'https://packagefeedproxy.microsoft.io/npm/'
    $pythonProxy = 'https://packagefeedproxy.microsoft.io/pypi/simple/'
    $nugetProxy = 'https://packagefeedproxy.microsoft.io/nuget/v3/index.json'
}

Describe '1ES native format updates' -Tag PackageFeeds {
    It 'updates only unscoped npm defaults, retaining private auth, scopes, and CA settings' {
        $before = "registry=https://registry.npmjs.org/`n@private:registry=https://private.example/npm/`n//private.example/:_authToken=`${TOKEN}`ncafile=/private/corporate.pem`n"
        $after = Set-1ESTextValue -Content $before -Key registry -Value $npmProxy
        $after | Should -Match ([regex]::Escape("registry = $npmProxy"))
        $after | Should -Match '@private:registry=https://private.example/npm/'
        $after | Should -Match '//private.example/:_authToken=\$\{TOKEN\}'
        $after | Should -Match 'cafile=/private/corporate.pem'
        (Set-1ESTextValue -Content $after -Key registry -Value $npmProxy) | Should -BeExactly $after
    }

    It 'preserves Yarn Classic and Modern settings and nested scoped credentials' {
        $classic = Set-1ESTextValue -Content "cache-folder `"/cache`"`nregistry `"https://registry.yarnpkg.com`"`n" -Key registry -Value $npmProxy -Format Yarn
        $classic | Should -Match 'cache-folder "/cache"'
        $classic | Should -Match ('registry "' + [regex]::Escape($npmProxy) + '"')
        $modern = "nodeLinker: node-modules`nnpmScopes:`n  private:`n    npmAuthToken: `"`${TOKEN}`"`n"
        $after = Set-1ESTextValue -Content $modern -Key npmRegistryServer -Value $npmProxy -Format Yaml
        $after | Should -Match ('npmRegistryServer: "' + [regex]::Escape($npmProxy) + '"')
        $after | Should -Match '    npmAuthToken: "\$\{TOKEN\}"'
        (Set-1ESTextValue -Content $after -Key npmRegistryServer -Value $npmProxy -Format Yaml) | Should -BeExactly $after
        $quoted = Set-1ESTextValue -Content "`"npmRegistryServer`": `"https://registry.npmjs.org`"`n" -Key npmRegistryServer -Value $npmProxy -Format Yaml
        ([regex]::Matches($quoted, 'npmRegistryServer')).Count | Should -Be 1
    }

    It 'refuses ambiguous YAML and structured authenticated Bun values without dropping data' {
        { Set-1ESTextValue -Content '{npmRegistryServer: "https://private.example"}' -Key npmRegistryServer -Value $npmProxy -Format Yaml } | Should -Throw '*manual*'
        { Set-1ESTextValue -Content "npmRegistryServer: &default https://private.example`nother: *default`n" -Key npmRegistryServer -Value $npmProxy -Format Yaml } | Should -Throw '*manual*'
        { Set-1ESTextValue -Content "[install]`nregistry = { url = `"https://private.example`", token = `"secret`" }`n" -Section install -Key registry -Value $npmProxy -Format Toml } | Should -Throw '*manual*'
    }

    It 'edits TOML tables without changing private scopes or other tables' {
        $before = "telemetry = false`n[install]`ncache = true`n[install.scopes]`nprivate = `"https://private.example/`"`n"
        $after = Set-1ESTextValue -Content $before -Section install -Key registry -Value $npmProxy -Format Toml
        $after | Should -Match 'cache = true'
        $after | Should -Match '\[install.scopes\]\nprivate = "https://private.example/"'
        (Set-1ESTextValue -Content $after -Section install -Key registry -Value $npmProxy -Format Toml) | Should -BeExactly $after
    }

    It 'normalizes public Python indexes including continuation lines but preserves private sources' {
        $before = "[global]`nindex-url = https://pypi.org/simple`nextra-index-url = https://private.example/simple`n    https://pypi.python.org/simple/`ntimeout = 41`n[install]`nindex-url = https://pypi.org/simple/`n"
        $after = Update-1ESPythonIni $before
        $after | Should -Not -Match 'https://pypi\.(org|python.org)'
        $after | Should -Match 'https://private.example/simple'
        $after | Should -Match 'timeout = 41'
        (Update-1ESPythonIni $after) | Should -BeExactly $after
    }

    It 'retains a private pip default and does not rewrite comments or arbitrary download URLs' {
        $before = "[global]`nindex-url = https://private.example/simple/`n# See https://pypi.org/help`nfind-links = https://files.pythonhosted.org/example.whl`n"
        (Update-1ESPythonIni $before) | Should -BeExactly $before
    }

    It 'prepares pip configuration even with no Python installation' {
        (Update-1ESPythonIni '') | Should -Match ('\[global\]\nindex-url = ' + [regex]::Escape($pythonProxy))
    }

    It 'configures old and current uv without creating a second default index' {
        $legacy = Update-1ESUvConfig "native-tls = true`n"
        $legacy | Should -Match ('index-url = "' + [regex]::Escape($pythonProxy) + '"')
        (Update-1ESUvConfig $legacy) | Should -BeExactly $legacy
        $modern = "[[index]]`nname = `"private`"`nurl = `"https://private.example/simple/`"`nexplicit = true`n[[index]]`nname = `"default`"`nurl = `"https://pypi.org/simple/`"`ndefault = true`n"
        $updated = Update-1ESUvConfig $modern
        $updated | Should -Match 'https://private.example/simple/'
        $updated | Should -Not -Match 'https://pypi.org'
        ([regex]::Matches($updated, 'default = true')).Count | Should -Be 1
        (Update-1ESUvConfig $updated) | Should -BeExactly $updated
    }

    It 'preserves private uv defaults and refuses duplicate defaults' {
        $private = "[[index]]`nurl = `"https://private.example/simple/`"`ndefault = true`n"
        (Update-1ESUvConfig $private -WarningAction SilentlyContinue) | Should -BeExactly $private
        { Update-1ESUvConfig ($private + $private) } | Should -Throw '*Multiple*'
    }

    It 'uses Cargo source replacement, avoids name collisions, and preserves private replacements' {
        $before = "[source.azure]`nregistry = `"https://private.example/cargo/`"`n[net]`ngit-fetch-with-cli = true`n"
        $after = Update-1ESCargoConfig $before
        $after | Should -Match 'replace-with = "microsoft-1es-1"'
        $after | Should -Match 'sparse\+https://packagefeedproxy.microsoft.io/cargo/index/'
        $after | Should -Match 'registry = "https://private.example/cargo/"'
        (Update-1ESCargoConfig $after) | Should -BeExactly $after
        $private = "[source.crates-io]`nreplace-with = `"company`"`n[source.company]`nlocal-registry = `"/private/cache`"`n"
        (Update-1ESCargoConfig $private -WarningAction SilentlyContinue) | Should -BeExactly $private
    }

    It 'reuses an existing Cargo proxy source without duplicating its registry URL' {
        $before = "[source.corporate]`nregistry = `"sparse+https://packagefeedproxy.microsoft.io/cargo/index/`"`n"
        $after = Update-1ESCargoConfig $before
        $after | Should -Match 'replace-with = "corporate"'
        ([regex]::Matches($after, 'sparse\+https://packagefeedproxy.microsoft.io/cargo/index/')).Count | Should -Be 1
        (Update-1ESCargoConfig $after) | Should -BeExactly $after
    }

    It 'preserves NuGet private sources, credentials, mappings, and clear behavior' {
        $before = @'
<configuration>
  <packageSources><clear /><add key="nuget.org" value="https://api.nuget.org/v3/index.json" /><add key="private" value="https://private.example/nuget/v3/index.json" /></packageSources>
  <packageSourceCredentials><private><add key="Username" value="user" /><add key="Password" value="encrypted" /></private></packageSourceCredentials>
  <packageSourceMapping><packageSource key="nuget.org"><package pattern="*" /></packageSource><packageSource key="private"><package pattern="Private.*" /></packageSource></packageSourceMapping>
  <config><add key="globalPackagesFolder" value="/cache" /></config>
</configuration>
'@
        $after = Update-1ESNuGetConfig $before
        $document = [xml] $after
        $document.SelectSingleNode('/configuration/packageSources/clear') | Should -Not -BeNullOrEmpty
        $document.SelectSingleNode('/configuration/disabledPackageSources/add[@key="nuget.org"]').value | Should -Be 'true'
        $document.SelectSingleNode('/configuration/packageSources/add[@key="Microsoft.PackageFeedProxy"]').protocolVersion | Should -Be '3'
        $document.SelectSingleNode('/configuration/packageSourceCredentials/private/add[@key="Password"]').value | Should -Be 'encrypted'
        $document.SelectSingleNode('/configuration/packageSourceMapping/packageSource[@key="private"]/package').pattern | Should -Be 'Private.*'
        $document.SelectSingleNode('/configuration/packageSourceMapping/packageSource[@key="Microsoft.PackageFeedProxy"]/package').pattern | Should -Be '*'
        $document.SelectSingleNode('/configuration/config/add').value | Should -Be '/cache'
        (Update-1ESNuGetConfig $after) | Should -BeExactly $after
    }

    It 'disables inherited public NuGet names but never a private source named nuget.org' {
        $inherited = Join-Path $TestDrive lower.config
        [IO.File]::WriteAllText($inherited, '<configuration><packageSources><add key="public" value="https://api.nuget.org/v3/index.json" /></packageSources></configuration>')
        $after = [xml](Update-1ESNuGetConfig -Content '<configuration />' -InheritedFiles $inherited)
        $after.SelectSingleNode('/configuration/disabledPackageSources/add[@key="public"]').value | Should -Be 'true'
        $private = '<configuration><packageSources><add key="nuget.org" value="https://private.example/v3/index.json" /></packageSources></configuration>'
        $after = [xml](Update-1ESNuGetConfig $private)
        $after.SelectSingleNode('/configuration/disabledPackageSources/add[@key="nuget.org"]') | Should -BeNullOrEmpty
    }

    It 'does not let a trailing NuGet clear undo managed entries' {
        $before = '<configuration><packageSources><add key="Microsoft.PackageFeedProxy" value="https://packagefeedproxy.microsoft.io/nuget/v3/index.json" /><clear /></packageSources><disabledPackageSources><add key="nuget.org" value="false" /><clear /></disabledPackageSources></configuration>'
        $after = [xml](Update-1ESNuGetConfig $before)
        $after.configuration.packageSources.LastChild.key | Should -Be 'Microsoft.PackageFeedProxy'
        $after.SelectSingleNode('/configuration/disabledPackageSources/add[@key="nuget.org"]').value | Should -Be 'true'
        (Update-1ESNuGetConfig $after.OuterXml) | Should -BeExactly $after.OuterXml
    }

    It 'reuses an inherited NuGet proxy name instead of adding duplicate sources' {
        $inherited = Join-Path $TestDrive proxy.config
        [IO.File]::WriteAllText($inherited, ('<configuration><packageSources><add key="corporate" value="' + $nugetProxy + '" /></packageSources></configuration>'))
        $after = [xml](Update-1ESNuGetConfig -Content '<configuration />' -InheritedFiles $inherited)
        @($after.SelectNodes('/configuration/packageSources/add')).Count | Should -Be 1
        $after.SelectSingleNode('/configuration/packageSources/add').key | Should -Be corporate
        (Update-1ESNuGetConfig -Content $after.OuterXml -InheritedFiles $inherited) | Should -BeExactly $after.OuterXml
    }

    It 'does not resurrect NuGet mapping patterns removed by a higher-precedence clear' {
        $inherited = Join-Path $TestDrive mappings.config
        [IO.File]::WriteAllText($inherited, '<configuration><packageSourceMapping><packageSource key="nuget.org"><package pattern="*" /></packageSource></packageSourceMapping></configuration>')
        $before = '<configuration><packageSourceMapping><clear /><packageSource key="private"><package pattern="Private.*" /></packageSource></packageSourceMapping></configuration>'
        $after = [xml](Update-1ESNuGetConfig -Content $before -InheritedFiles $inherited -WarningAction SilentlyContinue)
        $after.SelectSingleNode('/configuration/packageSourceMapping/packageSource[@key="Microsoft.PackageFeedProxy"]') | Should -BeNullOrEmpty
        $after.SelectSingleNode('/configuration/packageSourceMapping/packageSource[@key="private"]/package').pattern | Should -Be 'Private.*'
    }

    It 'rejects malformed XML instead of publishing replacement configuration' {
        { Update-1ESNuGetConfig '<configuration><broken>' } | Should -Throw
    }
}

Describe '1ES safe file publication' -Tag PackageFeeds {
    It 'backs up before replacing and does not write or back up an idempotent rerun' {
        $path = Join-Path $TestDrive npmrc
        [IO.File]::WriteAllText($path, 'old')
        Write-1ESConfigText -Path $path -Content 'new' | Should -BeTrue
        $backups = @(Get-ChildItem -LiteralPath $TestDrive -Filter 'npmrc.1es-backup-*')
        $backups.Count | Should -Be 1
        [IO.File]::ReadAllText($backups[0].FullName) | Should -Be 'old'
        Write-1ESConfigText -Path $path -Content 'new' | Should -BeFalse
        @(Get-ChildItem -LiteralPath $TestDrive -Filter 'npmrc.1es-backup-*').Count | Should -Be 1
    }

    It 'does not create directories, configuration, or backups under WhatIf' {
        $path = Join-Path $TestDrive 'new/pip.ini'
        Write-1ESConfigText -Path $path -Content '[global]' -WhatIf | Should -BeFalse
        Test-Path -LiteralPath (Split-Path $path) | Should -BeFalse
    }

    It 'refuses repository-local destinations even when selected by a client override' {
        { Write-1ESConfigText -Path (Join-Path $PSScriptRoot '../.npmrc') -Content 'registry=example' } | Should -Throw '*repository-local*'
        { Write-1ESConfigText -Path '.npmrc' -Content 'registry=example' } | Should -Throw '*absolute*'
    }

    It 'refuses a directory link that would write into a repository subdirectory' -Skip:($env:OS -eq 'Windows_NT') {
        $repository = Join-Path $TestDrive linked-repository
        $null = [IO.Directory]::CreateDirectory((Join-Path $repository '.git'))
        $target = [IO.Directory]::CreateDirectory((Join-Path $repository config))
        $link = Join-Path $TestDrive linked-config
        $null = New-Item -ItemType SymbolicLink -Path $link -Target $target.FullName
        { Write-1ESConfigText -Path (Join-Path $link npmrc) -Content 'registry=example' } | Should -Throw '*repository-local*'
        Test-Path -LiteralPath (Join-Path $target.FullName npmrc) | Should -BeFalse
    }

    It 'reports individual failures without exposing parser values or stopping other steps' {
        $result = Invoke-1ESConfigurationStep -Name npm -Client missing-client -Action { throw 'secret-token-must-not-be-logged' } -WarningVariable messages
        $result.Status | Should -Be Failed
        ($messages -join '') | Should -Not -Match 'secret-token'
        $result = Invoke-1ESConfigurationStep -Name npm -Client missing-client -Action { $true }
        $result.Status | Should -Be Applied
        $result.Availability | Should -Match 'Not installed'
    }
}

Describe '1ES Windows scope selection without touching the host' -Tag PackageFeeds {
    BeforeEach {
        $savedEnvironment = @{}
        foreach ($name in @('OS', 'USERPROFILE', 'APPDATA', 'LOCALAPPDATA', 'ProgramData', 'ProgramFiles(x86)', 'CARGO_HOME', 'XDG_CONFIG_HOME', 'NPM_CONFIG_USERCONFIG', 'NPM_CONFIG_GLOBALCONFIG', 'NPM_CONFIG_PREFIX', 'PNPM_CONFIG_HOME')) {
            $savedEnvironment[$name] = [Environment]::GetEnvironmentVariable($name, 'Process')
        }
        $env:OS = 'Windows_NT'
        $env:USERPROFILE = Join-Path $TestDrive user
        $env:APPDATA = Join-Path $TestDrive roaming
        $env:LOCALAPPDATA = Join-Path $TestDrive local
        $env:ProgramData = Join-Path $TestDrive machine
        ${env:ProgramFiles(x86)} = Join-Path $TestDrive programs
        $env:CARGO_HOME = Join-Path $TestDrive ('custom-cargo-' + [guid]::NewGuid().ToString('N'))
        $env:XDG_CONFIG_HOME = $null
        $env:NPM_CONFIG_USERCONFIG = $null
        $env:NPM_CONFIG_GLOBALCONFIG = $null
        $env:NPM_CONFIG_PREFIX = $null
        $env:PNPM_CONFIG_HOME = $null
        $script:written = @{}
        Mock Write-Host {}
        Mock Write-Warning {}
        Mock Out-Host {}
        Mock Get-Command { $null }
        Mock Read-1ESConfigText { '' }
        Mock Write-1ESConfigText { $script:written[$Path] = $Content; $true }
        Mock Set-1ESEnvironmentValue { $true }
    }
    AfterEach {
        foreach ($name in $savedEnvironment.Keys) { [Environment]::SetEnvironmentVariable($name, $savedEnvironment[$name], 'Process') }
    }

    It 'prepares machine defaults before clients are installed' {
        $results = @(Set-1ESPackageFeedProxyConfiguration -Scope Machine)
        @($results | Where-Object Status -EQ Failed).Count | Should -Be 0
        $script:written[(Join-Path $env:ProgramData 'pip/pip.ini')] | Should -Match 'index-url'
        $script:written[(Join-Path $env:ProgramData 'uv/uv.toml')] | Should -Match 'index-url'
        $script:written[(Join-Path $env:ProgramData 'pdm/pdm/config.toml')] | Should -Match '\[pypi\]'
        Should -Invoke Set-1ESEnvironmentValue -ParameterFilter { $Name -eq 'COREPACK_NPM_REGISTRY' -and $Target -eq 'Machine' } -Times 1
        @($script:written.Keys | Where-Object { $_ -like "$env:USERPROFILE*" }).Count | Should -Be 0
    }

    It 'prepares user defaults, honors CARGO_HOME, and never writes machine configuration' {
        $results = @(Set-1ESPackageFeedProxyConfiguration -Scope User)
        @($results | Where-Object Status -EQ Failed).Count | Should -Be 0
        $script:written[(Join-Path $env:CARGO_HOME config.toml)] | Should -Match 'source.crates-io'
        $script:written[(Join-Path $env:USERPROFILE '.yarnrc.yml')] | Should -Match 'npmRegistryServer'
        $script:written[(Join-Path $env:LOCALAPPDATA 'pnpm/config/rc')] | Should -Match 'registry'
        $script:written[(Join-Path $env:LOCALAPPDATA 'pnpm/config/auth.ini')] | Should -Match 'registry'
        @($script:written.Keys | Where-Object { $_ -like "$env:ProgramData*" }).Count | Should -Be 0
    }

    It 'honors selected npm and legacy Cargo files' {
        $env:NPM_CONFIG_USERCONFIG = Join-Path $TestDrive selected-npmrc
        $legacy = Join-Path $env:CARGO_HOME config
        $null = [IO.Directory]::CreateDirectory($env:CARGO_HOME)
        [IO.File]::WriteAllText($legacy, '')
        $null = Set-1ESPackageFeedProxyConfiguration -Scope User
        $script:written.ContainsKey($env:NPM_CONFIG_USERCONFIG) | Should -BeTrue
        $script:written.ContainsKey($legacy) | Should -BeTrue
        $script:written.ContainsKey((Join-Path $env:CARGO_HOME config.toml)) | Should -BeFalse
    }

    It 'updates both explicitly selected and installed npm global paths' {
        $env:NPM_CONFIG_GLOBALCONFIG = Join-Path $TestDrive selected-global-npmrc
        $script:reportedNpmConfig = Join-Path $TestDrive installed-global-npmrc
        Mock Get-Command { [pscustomobject]@{ Name = 'npm' } } -ParameterFilter { $Name -eq 'npm' }
        Mock Get-1ESNativeSetting { $script:reportedNpmConfig }
        Mock Test-1ESNativeConfiguration { 'Effective setting verified' }
        $null = Set-1ESPackageFeedProxyConfiguration -Scope Machine
        $script:written.ContainsKey($env:NPM_CONFIG_GLOBALCONFIG) | Should -BeTrue
        $script:written.ContainsKey($script:reportedNpmConfig) | Should -BeTrue
    }

    It 'reuses an existing npm prefix configuration when npm is not installed' {
        $env:NPM_CONFIG_PREFIX = Join-Path $TestDrive existing-prefix
        $existing = Join-Path $env:NPM_CONFIG_PREFIX 'etc/npmrc'
        $null = [IO.Directory]::CreateDirectory((Split-Path $existing))
        [IO.File]::WriteAllText($existing, 'cache=/existing')
        $null = Set-1ESPackageFeedProxyConfiguration -Scope Machine
        $script:written.ContainsKey($existing) | Should -BeTrue
        Should -Invoke Set-1ESEnvironmentValue -ParameterFilter { $Name -eq 'NPM_CONFIG_GLOBALCONFIG' -and $Value -eq $existing -and $Target -eq 'Machine' } -Times 1
    }

    It 'continues other clients after a failure, then terminates without exposing secrets' {
        Mock Write-1ESConfigText { throw 'secret-parser-value' } -ParameterFilter { $Path -like '*.yarnrc.yml' }
        { Set-1ESPackageFeedProxyConfiguration -Scope User } | Should -Throw '*Yarn Modern*'
        $script:written.ContainsKey((Join-Path $env:CARGO_HOME config.toml)) | Should -BeTrue
    }

    Describe '1ES native inspection isolation' -Tag PackageFeeds {
        It 'disables Corepack downloads only during inspection and restores its environment after failures' {
            $previous = $env:COREPACK_ENABLE_NETWORK
            try {
                $env:COREPACK_ENABLE_NETWORK = 'original'
                function Test-1ESNativeClient {
                    if ($env:COREPACK_ENABLE_NETWORK -ne '0') { throw 'Corepack network was not disabled.' }
                    'configured'
                }
                Get-1ESNativeSetting Test-1ESNativeClient @() | Should -Be configured
                $env:COREPACK_ENABLE_NETWORK | Should -Be original
                function Test-1ESNativeClient { throw 'Inspection failed.' }
                { Get-1ESNativeSetting Test-1ESNativeClient @() } | Should -Throw
                $env:COREPACK_ENABLE_NETWORK | Should -Be original
            } finally { $env:COREPACK_ENABLE_NETWORK = $previous }
        }

        It 'suppresses dotnet first-run certificates and telemetry without persisting inspection settings' {
            $names = @('DOTNET_SKIP_FIRST_TIME_EXPERIENCE', 'DOTNET_CLI_TELEMETRY_OPTOUT', 'DOTNET_GENERATE_ASPNET_CERTIFICATE', 'DOTNET_NOLOGO', 'DOTNET_CLI_UI_LANGUAGE')
            $previous = @{}
            foreach ($name in $names) { $previous[$name] = [Environment]::GetEnvironmentVariable($name, 'Process') }
            function dotnet {
                $env:DOTNET_GENERATE_ASPNET_CERTIFICATE | Should -Be false
                $env:DOTNET_SKIP_FIRST_TIME_EXPERIENCE | Should -Be 1
                $env:DOTNET_CLI_TELEMETRY_OPTOUT | Should -Be 1
                'sources'
            }
            Get-1ESNativeSetting dotnet @() | Should -Be sources
            foreach ($name in $names) { [Environment]::GetEnvironmentVariable($name, 'Process') | Should -BeExactly $previous[$name] }
        }
    }

    It 'rejects SYSTEM instead of writing user defaults to the wrong profile' {
        $env:USERPROFILE = 'C:\Windows\System32\config\systemprofile'
        { Set-1ESPackageFeedProxyConfiguration -Scope User } | Should -Throw '*interactive user*'
        Should -Invoke Write-1ESConfigText -Times 0
    }
}
