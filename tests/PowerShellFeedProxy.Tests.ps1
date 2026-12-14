# Repository setup is extracted, never dot-sourced or executed against real stores.
            Describe 'Windows PowerShell 5.1 per-user repository coverage' {
                BeforeAll {
                    $source = Join-Path $PSScriptRoot '..' 'altered-carbon.ps1'
                    $ast = [System.Management.Automation.Language.Parser]::ParseFile($source, [ref]$null, [ref]$null)
                    $helper = $ast.Find({
                        param($node)
                        $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
                        $node.Name -eq 'Initialize-WindowsPowerShell51Repository'
                    }, $false)
                    $repository = $ast.Find({
                        param($node)
                        $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
                        $node.Name -eq 'Initialize-PSModuleRepository'
                    }, $false)
                    $script:repositoryDefinition = $repository.Body.GetScriptBlock()
                    $script:wrapper = $ast.Find({
                        param($node)
                        $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
                        $node.Name -eq 'Set-1ESPackageFeedProxy'
                    }, $false)

                    # Replace only unmockable platform/identity APIs, including the serialized worker.
                    # All module imports, repository operations, and child launches remain mocked.
                    $helperText = $helper.Extent.Text
                    $apiMocks = @{
                        '[Environment]::OSVersion.Platform' = '(Get-TestWindowsPlatform)'
                        '[Security.Principal.WindowsIdentity]::GetCurrent().User.Value' = '(Get-TestWindowsSid)'
                        "[Environment]::GetFolderPath('UserProfile')" = '(Get-TestWindowsProfile -Name UserProfile)'
                        "[Environment]::GetFolderPath('LocalApplicationData')" = '(Get-TestWindowsProfile -Name LocalAppData)'
                    }
                    foreach ($api in $apiMocks.Keys) {
                        if (-not $helperText.Contains($api)) { throw "Expected platform API seam was not found: $api" }
                        $helperText = $helperText.Replace($api, $apiMocks[$api])
                    }
                    Invoke-Expression $helperText
                    $helperAst = [System.Management.Automation.Language.Parser]::ParseInput($helperText, [ref]$null, [ref]$null)
                    $workerAssignment = $helperAst.Find({
                        param($node)
                        $node -is [System.Management.Automation.Language.AssignmentStatementAst] -and
                        $node.Left -is [System.Management.Automation.Language.VariableExpressionAst] -and
                        $node.Left.VariablePath.UserPath -eq 'configure'
                    }, $true)
                    $script:repositoryWorker = $workerAssignment.Right.Expression.ScriptBlock.GetScriptBlock()

                    function Get-TestWindowsPlatform {}
                    function Get-TestWindowsSid {}
                    function Get-TestWindowsProfile { param($Name) }
                    function Invoke-TestWindowsPowerShell {
                        param([switch]$NoLogo, [switch]$NoProfile, [switch]$NonInteractive, $EncodedCommand)
                    }
                    function Initialize-PSModuleRepository { param([switch]$Work) }
                    function Get-PackageProvider { [CmdletBinding()] param($Name, [switch]$ListAvailable) }
                }

                BeforeEach {
                    $script:oldWindowsEnvironment = @{
                        SystemRoot = $env:SystemRoot; USERPROFILE = $env:USERPROFILE; LOCALAPPDATA = $env:LOCALAPPDATA
                    }
                    $env:SystemRoot = $TestDrive
                    $env:USERPROFILE = "$TestDrive/Owner's üser"
                    $env:LOCALAPPDATA = "$env:USERPROFILE/Local AppData"
                    $script:windowsProfiles = @{ UserProfile = $env:USERPROFILE; LocalAppData = $env:LOCALAPPDATA }
                    $script:windowsSid = 'S-1-5-21-1234-5678-9012-1001'
                    $script:hostRuntime = @{ PSEdition = 'Core'; PSVersion = [version]'7.6' }
                    $script:childRuntime = @{ PSEdition = 'Desktop'; PSVersion = [version]'5.1' }
                    $script:childActive = $false
                    $script:childProgram = $null
                    $script:childContext = $null
                    $script:windowsModules = @(
                        [pscustomobject]@{ Version = [version]'1.0.0.1'; Path = 'unsupported-1.x.psd1' }
                        [pscustomobject]@{ Version = [version]'2.1.0'; Path = 'older-2.x.psd1' }
                        [pscustomobject]@{ Version = [version]'2.2.5'; Path = 'selected-2.x.psd1' }
                        [pscustomobject]@{ Version = [version]'3.0.0'; Path = 'unsupported-3.x.psd1' }
                    )
                    Mock Write-Warning {}
                    Mock Get-TestWindowsPlatform { [PlatformID]::Win32NT }
                    Mock Get-TestWindowsSid { $script:windowsSid }
                    Mock Get-TestWindowsProfile { $script:windowsProfiles[$Name] }
                    Mock Get-Variable {
                        if ($script:childActive) { $script:childRuntime } else { $script:hostRuntime }
                    } -ParameterFilter { $Name -eq 'PSVersionTable' }
                    Mock Join-Path { 'Invoke-TestWindowsPowerShell' } -ParameterFilter {
                        $ChildPath -match '^(System32|Sysnative)\\WindowsPowerShell\\v1\.0\\powershell\.exe$'
                    }
                    Mock Test-Path { $true } -ParameterFilter { $LiteralPath -eq 'Invoke-TestWindowsPowerShell' -and $PathType -eq 'Leaf' }
                    Mock Get-Command { [pscustomobject]@{ ScriptBlock = $script:repositoryDefinition } } -ParameterFilter {
                        $Name -eq 'Initialize-PSModuleRepository' -and $CommandType -eq 'Function'
                    }
                    Mock Get-Module { $script:windowsModules } -ParameterFilter { $Name -eq 'PowerShellGet' -and $ListAvailable }
                    Mock Get-PackageProvider { [pscustomobject]@{ Version = [version]'2.8.5.208' } }
                    Mock Import-Module {} -ParameterFilter { $Name -eq 'selected-2.x.psd1' -and $Force }
                    Mock Set-Item {} -ParameterFilter { $Path -eq 'Function:\Initialize-PSModuleRepository' }
                    Mock Initialize-PSModuleRepository {}
                    Mock Invoke-WebRequest { throw 'No downloads are allowed.' }
                    Mock Invoke-RestMethod { throw 'No downloads are allowed.' }
                    Mock Invoke-TestWindowsPowerShell {
                        $script:childProgram = [Text.Encoding]::Unicode.GetString([Convert]::FromBase64String($EncodedCommand))
                        $payloadMatch = [regex]::Match($script:childProgram, "FromBase64String\('(?<Payload>[^']+)'\)")
                        $script:childContext = [Text.Encoding]::UTF8.GetString(
                            [Convert]::FromBase64String($payloadMatch.Groups['Payload'].Value)) | ConvertFrom-Json
                        $script:childActive = $true
                        try {
                            & $script:repositoryWorker -Context $script:childContext
                            $global:LASTEXITCODE = 0
                        } catch {
                            $_.Exception.Message
                            $global:LASTEXITCODE = 1
                        } finally {
                            $script:childActive = $false
                        }
                    }
                }

                AfterEach {
                    $env:SystemRoot = $script:oldWindowsEnvironment.SystemRoot
                    $env:USERPROFILE = $script:oldWindowsEnvironment.USERPROFILE
                    $env:LOCALAPPDATA = $script:oldWindowsEnvironment.LOCALAPPDATA
                }

                It 'configures the inherited user token with installed PowerShellGet 2.x and safely encoded function-only input' {
                    Initialize-WindowsPowerShell51Repository | Should -BeExactly 'Configured'
                    Should -Invoke Invoke-TestWindowsPowerShell -Times 1 -Exactly -ParameterFilter { $NoLogo -and $NoProfile -and $NonInteractive }
                    Should -Invoke Import-Module -Times 1 -Exactly -ParameterFilter { $Name -eq 'selected-2.x.psd1' -and $Force }
                    Should -Invoke Initialize-PSModuleRepository -Times 1 -Exactly -ParameterFilter { $Work }
                    Should -Invoke Get-PackageProvider -Times 1 -Exactly -ParameterFilter { $Name -eq 'NuGet' -and $ListAvailable }
                    Should -Invoke Invoke-WebRequest -Times 0
                    Should -Invoke Invoke-RestMethod -Times 0
                    $script:childContext.Sid | Should -BeExactly $script:windowsSid
                    $script:childContext.UserProfile | Should -BeExactly $env:USERPROFILE
                    $script:childContext.LocalAppData | Should -BeExactly $env:LOCALAPPDATA
                    $script:childContext.Definition | Should -BeExactly $script:repositoryDefinition.ToString()
                    $errors = $null
                    $null = [System.Management.Automation.Language.Parser]::ParseInput($script:childProgram, [ref]$null, [ref]$errors)
                    $errors.Count | Should -Be 0
                    $script:childProgram | Should -Not -Match 'Start-Process|-Verb RunAs|-Credential'
                }

                It 'runs no Windows-only process on macOS' {
                    Mock Get-TestWindowsPlatform { [PlatformID]::Unix }
                    Initialize-WindowsPowerShell51Repository | Should -BeExactly 'UnsupportedPlatform'
                    Should -Invoke Invoke-TestWindowsPowerShell -Times 0
                    Should -Invoke Get-TestWindowsSid -Times 0
                    Should -Invoke Write-Warning -Times 1 -Exactly -ParameterFilter { $Message -like '*unsupported*' }
                }

                It 'reports an absent Windows PowerShell executable without launching or accessing stores' {
                    Mock Test-Path { $false } -ParameterFilter { $LiteralPath -eq 'Invoke-TestWindowsPowerShell' -and $PathType -eq 'Leaf' }
                    Initialize-WindowsPowerShell51Repository | Should -BeExactly 'HostNotInstalled'
                    Should -Invoke Invoke-TestWindowsPowerShell -Times 0
                    Should -Invoke Get-Module -Times 0
                    Should -Invoke Write-Warning -Times 1 -Exactly -ParameterFilter { $Message -like '*not installed*' }
                }

                It 'uses the current Windows PowerShell 5.1 host without launching another process' {
                    $script:hostRuntime = $script:childRuntime
                    Initialize-WindowsPowerShell51Repository | Should -BeExactly 'Configured'
                    Should -Invoke Invoke-TestWindowsPowerShell -Times 0
                    Should -Invoke Initialize-PSModuleRepository -Times 1 -Exactly -ParameterFilter { $Work }
                }

                It 'does not fall back to PowerShellGet 1.x in an existing Windows PowerShell 5.1 host' {
                    $script:hostRuntime = $script:childRuntime
                    $script:windowsModules = @($script:windowsModules | Where-Object { $_.Version.Major -eq 1 })
                    Initialize-WindowsPowerShell51Repository | Should -BeExactly 'PowerShellGet2NotInstalled'
                    Should -Invoke Invoke-TestWindowsPowerShell -Times 0
                    Should -Invoke Initialize-PSModuleRepository -Times 0
                    Should -Invoke Import-Module -Times 0
                }

                It 'does not assume PowerShellGet 1.x or 3.x can configure the 2.x store' {
                    $script:windowsModules = @($script:windowsModules | Where-Object { $_.Version.Major -ne 2 })
                    Initialize-WindowsPowerShell51Repository | Should -BeExactly 'PowerShellGet2NotInstalled'
                    Should -Invoke Import-Module -Times 0
                    Should -Invoke Initialize-PSModuleRepository -Times 0
                    Should -Invoke Write-Warning -Times 1 -Exactly -ParameterFilter { $Message -like '*PowerShellGet2NotInstalled*' }
                }

                It 'never bootstraps a missing NuGet provider' {
                    Mock Get-PackageProvider { @() }
                    Initialize-WindowsPowerShell51Repository | Should -BeExactly 'NuGetProviderNotInstalled'
                    Should -Invoke Initialize-PSModuleRepository -Times 0
                    Should -Invoke Import-Module -Times 0
                    Should -Invoke Invoke-WebRequest -Times 0
                    Should -Invoke Write-Warning -Times 1 -Exactly -ParameterFilter { $Message -like '*NuGetProviderNotInstalled*' }
                }

                It 'rejects a child that is not Windows PowerShell 5.1' {
                    $script:childRuntime = @{ PSEdition = 'Core'; PSVersion = [version]'7.6' }
                    Initialize-WindowsPowerShell51Repository | Should -BeExactly 'UnsupportedVersion'
                    Should -Invoke Get-Module -Times 0
                    Should -Invoke Initialize-PSModuleRepository -Times 0
                }

                It 'rejects a changed child identity before accessing module or repository stores' {
                    Mock Get-TestWindowsSid {
                        if ($script:childActive) { 'S-1-5-21-9999-9999-9999-1001' } else { $script:windowsSid }
                    }
                    { Initialize-WindowsPowerShell51Repository } | Should -Throw '*different user identity*'
                    Should -Invoke Get-Module -Times 0
                    Should -Invoke Initialize-PSModuleRepository -Times 0
                }

                It 'rejects inherited profile paths belonging to a different user' {
                    $env:LOCALAPPDATA = "$TestDrive/Another user"
                    { Initialize-WindowsPowerShell51Repository } | Should -Throw '*mismatched user-profile paths*'
                    Should -Invoke Get-Module -Times 0
                    Should -Invoke Initialize-PSModuleRepository -Times 0
                }

                It 'terminates on real repository registration failure rather than reporting unsupported' {
                    Mock Initialize-PSModuleRepository { throw 'Repository registration failed' }
                    { Initialize-WindowsPowerShell51Repository } | Should -Throw '*exit 1*Repository registration failed*'
                    Should -Invoke Write-Warning -Times 0
                }

                It 'terminates if the child fails to report its result' {
                    Mock Invoke-TestWindowsPowerShell { $global:LASTEXITCODE = 0; 'unrecognized output' }
                    { Initialize-WindowsPowerShell51Repository } | Should -Throw '*did not report a valid result*'
                }

                It 'is invoked only inside the wrapper User branch' {
                    $userBranch = $script:wrapper.Find({
                        param($node)
                        $node -is [System.Management.Automation.Language.IfStatementAst] -and
                        $node.Clauses[0].Item1.Extent.Text -eq '$Scope -eq ''User'''
                    }, $true)
                    $userBranch | Should -Not -BeNullOrEmpty
                    $calls = $userBranch.Clauses[0].Item2.FindAll({
                        param($node)
                        $node -is [System.Management.Automation.Language.CommandAst] -and
                        $node.GetCommandName() -eq 'Initialize-WindowsPowerShell51Repository'
                    }, $true)
                    $calls.Count | Should -Be 1
                }
            }

Describe '<Platform> Work PowerShell feed defaults' -ForEach @(
    @{ Platform = 'Windows' }
    @{ Platform = 'macOS' }
) {
    BeforeAll {
        $source = Join-Path $PSScriptRoot '..' 'altered-carbon.ps1'
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($source, [ref]$null, [ref]$null)
        $definition = $ast.Find({
            param($node)
            $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
            $node.Name -eq 'Initialize-PSModuleRepository'
        }, $false)
        Invoke-Expression $definition.Extent.Text
        $macSource = Get-Content (Join-Path $PSScriptRoot '..' 'altered-carbon-mac.sh') -Raw
        $match = [regex]::Match($macSource, '(?s)initialize_ps_repository\(\) \{.*?-Command ''(?<Program>.*?)''\r?\n\}')
        if (-not $match.Success) { throw 'Could not extract macOS repository setup.' }
        $macProgram = [scriptblock]::Create($match.Groups['Program'].Value)
        $originalMode = $env:ALTERED_CARBON_MODULE_MODE

        function Invoke-FeedSetup {
            param([switch] $Personal)
            if ($Platform -eq 'Windows') {
                Initialize-PSModuleRepository -Work:(-not $Personal)
            } else {
                $env:ALTERED_CARBON_MODULE_MODE = if ($Personal) { 'personal' } else { 'work' }
                & $macProgram
            }
        }

        function Get-PSRepository { [CmdletBinding()] param($Name) }
        function Register-PSRepository { [CmdletBinding()] param($Name, $SourceLocation, $ScriptSourceLocation, $InstallationPolicy, $Credential) }
        function Set-PSRepository { [CmdletBinding()] param($Name, $SourceLocation, $ScriptSourceLocation, $InstallationPolicy, $Credential) }
        function Unregister-PSRepository { [CmdletBinding()] param($Name) }
        function Get-PSResourceRepository { [CmdletBinding()] param($Name) }
        function Register-PSResourceRepository { [CmdletBinding()] param($Name, $Uri, $Priority, [switch]$Trusted, $CredentialInfo, $CredentialProvider) }
        function Set-PSResourceRepository { [CmdletBinding()] param($Name, $Uri, $Priority, [switch]$Trusted, $CredentialInfo, $CredentialProvider) }
        function Unregister-PSResourceRepository { [CmdletBinding()] param($Name) }
        function Install-AzArtifactsCredentialProvider { throw 'Provider installation is not part of repository registration.' }
    }

    AfterAll {
        $env:ALTERED_CARBON_MODULE_MODE = $originalMode
    }

    BeforeEach {
        $script:psRepositories = @()
        $script:resourceRepositories = @()
        Mock Write-Warning {}
        Mock Invoke-WebRequest { throw 'Repository setup must not download providers.' }
        Mock Invoke-RestMethod { throw 'Repository setup must not download providers.' }
        Mock Install-AzArtifactsCredentialProvider { throw 'Repository setup must not install providers.' }
        Mock Get-Command { [pscustomobject]@{ Name = $Name } } -ParameterFilter {
            $Name -in @('Get-PSRepository', 'Get-PSResourceRepository')
        }
        Mock Get-Command {
            if ($ArgumentList[0] -ne 'azure-powershell' -or
                ($Name -eq 'Register-PSResourceRepository' -and
                 $ArgumentList[1] -ne 'https://packagefeedproxy.microsoft.io/powershell/v3/index.json')) {
                throw 'Dynamic CredentialProvider discovery must use the target repository arguments.'
            }
            [pscustomobject]@{ Parameters = @{ CredentialProvider = $true } }
        } -ParameterFilter {
            $Name -in @('Register-PSResourceRepository', 'Set-PSResourceRepository')
        }
        Mock Get-PSRepository { $script:psRepositories }
        Mock Get-PSResourceRepository { $script:resourceRepositories }
        Mock Register-PSRepository {
            $script:psRepositories += [pscustomobject]@{
                Name = $Name; SourceLocation = $SourceLocation; ScriptSourceLocation = $ScriptSourceLocation
                InstallationPolicy = 'Untrusted'
            }
        }
        Mock Register-PSResourceRepository {
            $script:resourceRepositories += [pscustomobject]@{
                Name = $Name; Uri = $Uri; Priority = $Priority; Trusted = $false
                CredentialProvider = $CredentialProvider
            }
        }
        Mock Set-PSRepository {
            ($script:psRepositories | Where-Object Name -EQ $Name).ScriptSourceLocation = $ScriptSourceLocation
        }
        Mock Set-PSResourceRepository {
            $repository = $script:resourceRepositories | Where-Object Name -EQ $Name
            if ($null -ne $Priority) { $repository.Priority = $Priority }
            if ($CredentialProvider) { $repository.CredentialProvider = $CredentialProvider }
        }
        Mock Unregister-PSRepository {
            $script:psRepositories = @($script:psRepositories | Where-Object Name -NE $Name)
        }
        Mock Unregister-PSResourceRepository {
            $script:resourceRepositories = @($script:resourceRepositories | Where-Object Name -NE $Name)
        }
    }

    It 'removes public PSGallery with supported cmdlets once while preserving custom and MAR registrations' {
        $custom = [pscustomobject]@{
            Name = 'Contoso'; SourceLocation = 'https://modules.example.test/v2'
            ScriptSourceLocation = 'https://scripts.example.test/v2'; InstallationPolicy = 'Trusted'
        }
        $mar = [pscustomobject]@{
            Name = 'MAR'; Uri = 'https://mcr.microsoft.com'; Priority = 20; Trusted = $true
            CredentialInfo = [pscustomobject]@{ VaultName = 'Existing'; SecretName = 'DoNotChange' }
        }
        $script:psRepositories = @($custom; [pscustomobject]@{
            Name = 'PSGallery'; SourceLocation = 'https://www.powershellgallery.com/api/v2'
            ScriptSourceLocation = 'https://www.powershellgallery.com/api/v2/items/psscript'
            InstallationPolicy = 'Trusted'
        })
        $script:resourceRepositories = @($mar; [pscustomobject]@{
            Name = 'PSGallery'; Uri = 'https://www.powershellgallery.com/api/v2'; Priority = 50; Trusted = $true
        })
        Invoke-FeedSetup | Should -BeExactly 'azure-powershell'
        Invoke-FeedSetup | Should -BeExactly 'azure-powershell'
        Should -Invoke Unregister-PSRepository -Times 1 -Exactly -ParameterFilter { $Name -eq 'PSGallery' }
        Should -Invoke Unregister-PSResourceRepository -Times 1 -Exactly -ParameterFilter { $Name -eq 'PSGallery' }
        Should -Invoke Register-PSRepository -Times 1 -Exactly -ParameterFilter {
            $Name -eq 'azure-powershell' -and
            $SourceLocation -eq 'https://packagefeedproxy.microsoft.io/powershell/v2' -and
            $ScriptSourceLocation -eq 'https://packagefeedproxy.microsoft.io/powershell/v2/' -and
            -not $PSBoundParameters.ContainsKey('InstallationPolicy') -and -not $PSBoundParameters.ContainsKey('Credential')
        }
        Should -Invoke Register-PSResourceRepository -Times 1 -Exactly -ParameterFilter {
            $Name -eq 'azure-powershell' -and $Uri -eq 'https://packagefeedproxy.microsoft.io/powershell/v3/index.json' -and
            $Priority -eq 0 -and $CredentialProvider -eq 'AzArtifacts' -and
            -not $PSBoundParameters.ContainsKey('Trusted') -and -not $PSBoundParameters.ContainsKey('CredentialInfo')
        }
        Should -Invoke Set-PSRepository -Times 0
        Should -Invoke Set-PSResourceRepository -Times 0
        Should -Invoke Install-AzArtifactsCredentialProvider -Times 0
        Should -Invoke Invoke-WebRequest -Times 0
        Should -Invoke Invoke-RestMethod -Times 0
        ($script:psRepositories | Where-Object Name -EQ 'Contoso') | Should -Be $custom
        ($script:resourceRepositories | Where-Object Name -EQ 'MAR') | Should -Be $mar
        @($script:psRepositories | Where-Object Name -EQ 'PSGallery').Count | Should -Be 0
        @($script:resourceRepositories | Where-Object Name -EQ 'PSGallery').Count | Should -Be 0
    }

    It 'adds missing script discovery and adjusts only managed priority without replacing trust or vault credentials' {
        $credentialInfo = [pscustomobject]@{ VaultName = 'Existing'; SecretName = 'DoNotChange' }
        $script:psRepositories = @([pscustomobject]@{
            Name = 'azure-powershell'; SourceLocation = 'https://packagefeedproxy.microsoft.io/powershell/v2'
            ScriptSourceLocation = ''; InstallationPolicy = 'Trusted'
        })
        $script:resourceRepositories = @([pscustomobject]@{
            Name = 'azure-powershell'; Uri = 'https://packagefeedproxy.microsoft.io/powershell/v3/index.json'
            Trusted = $true; Priority = 50; CredentialProvider = 'None'; CredentialInfo = $credentialInfo
        })
        Invoke-FeedSetup | Should -BeExactly 'azure-powershell'
        Invoke-FeedSetup | Should -BeExactly 'azure-powershell'
        Should -Invoke Set-PSRepository -Times 1 -Exactly -ParameterFilter {
            $Name -eq 'azure-powershell' -and $ScriptSourceLocation -eq 'https://packagefeedproxy.microsoft.io/powershell/v2/' -and
            -not $PSBoundParameters.ContainsKey('InstallationPolicy') -and -not $PSBoundParameters.ContainsKey('Credential')
        }
        Should -Invoke Set-PSResourceRepository -Times 1 -Exactly -ParameterFilter {
            $Name -eq 'azure-powershell' -and $Priority -eq 0 -and
            -not $PSBoundParameters.ContainsKey('Trusted') -and -not $PSBoundParameters.ContainsKey('CredentialInfo') -and
            -not $PSBoundParameters.ContainsKey('CredentialProvider') -and -not $PSBoundParameters.ContainsKey('Uri')
        }
        $script:psRepositories[0].InstallationPolicy | Should -BeExactly 'Trusted'
        $script:resourceRepositories[0].Trusted | Should -BeTrue
        $script:resourceRepositories[0].CredentialInfo | Should -Be $credentialInfo
    }

    It 'rejects a conflicting managed script source before changing either client' {
        $script:psRepositories = @([pscustomobject]@{
            Name = 'azure-powershell'; SourceLocation = 'https://packagefeedproxy.microsoft.io/powershell/v2'
            ScriptSourceLocation = 'https://scripts.example.test/v2'
        })
        { Invoke-FeedSetup } | Should -Throw '*different source*'
        Should -Invoke Register-PSRepository -Times 0
        Should -Invoke Register-PSResourceRepository -Times 0
        Should -Invoke Set-PSRepository -Times 0
        Should -Invoke Set-PSResourceRepository -Times 0
        Should -Invoke Unregister-PSRepository -Times 0
        Should -Invoke Unregister-PSResourceRepository -Times 0
    }

    It 'configures PSResourceGet even when PowerShellGet is unavailable without installing clients' {
        Mock Get-Command { $null } -ParameterFilter { $Name -eq 'Get-PSRepository' }
        Invoke-FeedSetup | Should -BeExactly 'azure-powershell'
        Should -Invoke Get-PSRepository -Times 0
        Should -Invoke Register-PSRepository -Times 0
        Should -Invoke Register-PSResourceRepository -Times 1 -Exactly
    }

    It 'supports older PSResourceGet without passing an unavailable CredentialProvider parameter' {
        Mock Get-Command { [pscustomobject]@{ Parameters = @{} } } -ParameterFilter {
            $Name -in @('Register-PSResourceRepository', 'Set-PSResourceRepository')
        }
        Invoke-FeedSetup | Should -BeExactly 'azure-powershell'
        $script:resourceRepositories[0].Priority = 50
        Invoke-FeedSetup | Should -BeExactly 'azure-powershell'
        Should -Invoke Register-PSResourceRepository -Times 1 -Exactly -ParameterFilter {
            $Priority -eq 0 -and -not $PSBoundParameters.ContainsKey('CredentialProvider')
        }
        Should -Invoke Set-PSResourceRepository -Times 1 -Exactly -ParameterFilter {
            $Priority -eq 0 -and -not $PSBoundParameters.ContainsKey('CredentialProvider')
        }
    }

    It 'does not swallow public PSGallery removal failure for <Client>' -TestCases @(
        @{ Client = 'PowerShellGet' }
        @{ Client = 'PSResourceGet' }
    ) {
        param($Client)
        if ($Client -eq 'PowerShellGet') {
            $script:psRepositories = @([pscustomobject]@{
                Name = 'PSGallery'; SourceLocation = 'https://www.powershellgallery.com/api/v2'
            })
            Mock Unregister-PSRepository { throw 'Cannot remove public source' }
        } else {
            $script:resourceRepositories = @([pscustomobject]@{
                Name = 'PSGallery'; Uri = 'https://www.powershellgallery.com/api/v2'
            })
            Mock Unregister-PSResourceRepository { throw 'Cannot remove public source' }
        }
        { Invoke-FeedSetup } | Should -Throw '*Cannot remove public source*'
    }

    It 'leaves Personal mode entirely unchanged' {
        Invoke-FeedSetup -Personal | Should -BeExactly 'PSGallery'
        Should -Invoke Get-Command -Times 0 -ParameterFilter { $Name -in @('Get-PSRepository', 'Get-PSResourceRepository') }
        Should -Invoke Get-PSRepository -Times 0
        Should -Invoke Get-PSResourceRepository -Times 0
        Should -Invoke Unregister-PSRepository -Times 0
        Should -Invoke Unregister-PSResourceRepository -Times 0
    }
}
