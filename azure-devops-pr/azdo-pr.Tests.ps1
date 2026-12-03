BeforeAll {
    # Dot-source the script to load its functions without executing Main.
    . "$PSScriptRoot/azdo-pr.ps1"
}

Describe 'azdo-pr' {
    It 'loads without executing Main' {
        Get-Command Invoke-Main -ErrorAction Stop | Should -Not -BeNullOrEmpty
    }

    Context 'Get-AzdoRepoNameFromUrl' {
        It 'parses an https _git url that carries a user@ prefix' {
            Get-AzdoRepoNameFromUrl 'https://mobilise@dev.azure.com/mobilise/NG-Mobilise/_git/NG-Mobilise' |
                Should -Be 'NG-Mobilise'
        }
        It 'url-decodes spaces in the repo segment' {
            Get-AzdoRepoNameFromUrl 'https://dev.azure.com/contoso/My%20Project/_git/My%20Repo' |
                Should -Be 'My Repo'
        }
        It 'parses the ssh v3 form (repo is the last path segment)' {
            Get-AzdoRepoNameFromUrl 'git@ssh.dev.azure.com:v3/contoso/Proj/MyRepo' | Should -Be 'MyRepo'
        }
        It 'strips a trailing .git and handles the legacy visualstudio.com host' {
            Get-AzdoRepoNameFromUrl 'https://contoso.visualstudio.com/Proj/_git/Repo.git' | Should -Be 'Repo'
        }
        It 'throws on an unrecognized url' {
            { Get-AzdoRepoNameFromUrl 'not-a-remote-url' } | Should -Throw
        }
    }

    Context 'Build-AzdoPrBody' {
        It 'prefixes source and target with refs/heads and carries title/description' {
            $b = Build-AzdoPrBody -Title 'T' -Description 'D' -SourceBranch 'feature/x' -TargetBranch 'main-api'
            $b.sourceRefName | Should -Be 'refs/heads/feature/x'
            $b.targetRefName | Should -Be 'refs/heads/main-api'
            $b.title         | Should -Be 'T'
            $b.description   | Should -Be 'D'
            $b.isDraft       | Should -BeFalse
        }
        It 'sets isDraft when -Draft is passed' {
            (Build-AzdoPrBody -Title T -Description D -SourceBranch s -TargetBranch t -Draft).isDraft |
                Should -BeTrue
        }
    }

    Context 'New-AzdoPrRequestPlan' {
        It 'builds the POST url with project and repo url-encoded' {
            $body = [pscustomobject]@{
                sourceRefName = 'refs/heads/s'; targetRefName = 'refs/heads/t'
                title = 'T'; description = 'D'; isDraft = $false
            }
            $plan = New-AzdoPrRequestPlan -Org 'https://dev.azure.com/contoso' -Project 'My Proj' -Repository 'My Repo' -Body $body
            $plan.Method | Should -Be 'POST'
            $plan.Url | Should -Be 'https://dev.azure.com/contoso/My%20Proj/_apis/git/repositories/My%20Repo/pullrequests?api-version=7.1'
            $plan.ContentType | Should -Match 'application/json'
        }
        It 'encodes the body as UTF-8 bytes (no BOM) that round-trip Swedish characters' {
            $body = [pscustomobject]@{
                sourceRefName = 'refs/heads/s'; targetRefName = 'refs/heads/t'
                title = 'Tä'; description = 'Brödtext med åäö'; isDraft = $false
            }
            $plan = New-AzdoPrRequestPlan -Org 'https://dev.azure.com/c' -Project P -Repository R -Body $body
            $decoded = [System.Text.Encoding]::UTF8.GetString($plan.BodyBytes)
            $decoded | Should -Match 'åäö'
            ($plan.BodyBytes[0] -eq 0xEF -and $plan.BodyBytes[1] -eq 0xBB -and $plan.BodyBytes[2] -eq 0xBF) | Should -BeFalse
            ($plan.Json | ConvertFrom-Json).sourceRefName | Should -Be 'refs/heads/s'
        }
    }

    Context 'Get-AzdoPrArtifactUri' {
        It 'builds the vstfs uri with %2F-encoded separators' {
            Get-AzdoPrArtifactUri -ProjectId 'p1' -RepositoryId 'r1' -PullRequestId 42 |
                Should -Be 'vstfs:///Git/PullRequestId/p1%2Fr1%2F42'
        }
    }

    Context 'Build-AzdoWorkItemLinkPatch' {
        It 'builds an add ArtifactLink relation op pointing at the PR' {
            $ops = Build-AzdoWorkItemLinkPatch -ArtifactUri 'vstfs:///Git/PullRequestId/a%2Fb%2F1'
            $ops[0].op | Should -Be 'add'
            $ops[0].path | Should -Be '/relations/-'
            $ops[0].value.rel | Should -Be 'ArtifactLink'
            $ops[0].value.url | Should -Be 'vstfs:///Git/PullRequestId/a%2Fb%2F1'
            $ops[0].value.attributes.name | Should -Be 'Pull Request'
        }
    }

    Context 'Get-AzdoPrWebUrl' {
        It 'builds the human-facing PR url' {
            Get-AzdoPrWebUrl -Org 'https://dev.azure.com/c' -Project 'My Proj' -Repository 'My Repo' -PullRequestId 7 |
                Should -Be 'https://dev.azure.com/c/My%20Proj/_git/My%20Repo/pullrequest/7'
        }
    }

    Context 'Get-AzdoAuthHeader' {
        It 'builds a Basic header from the PAT env var' {
            $env:TEST_FAKE_PAT = 'secret123'
            (Get-AzdoAuthHeader -PatEnvVar 'TEST_FAKE_PAT').Authorization | Should -Match '^Basic '
            Remove-Item Env:TEST_FAKE_PAT
        }
        It 'throws when the PAT env var is missing or empty' {
            { Get-AzdoAuthHeader -PatEnvVar 'DEFINITELY_NOT_SET_PAT_XYZ' } | Should -Throw '*DEFINITELY_NOT_SET_PAT_XYZ*'
        }
    }

    Context 'Resolve-AzdoConfig' {
        BeforeAll {
            $script:tmp = Join-Path ([System.IO.Path]::GetTempPath()) ("azdoprcfg_" + [guid]::NewGuid().ToString('N'))
            $sub = Join-Path $script:tmp 'a/b/c'
            New-Item -ItemType Directory -Force -Path $sub | Out-Null
            @{
                org = 'https://dev.azure.com/contoso'; project = 'Proj'; patEnvVar = 'MY_PAT'
                defaultTargetBranch = 'main-api'; repository = 'MyRepo'
            } | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $script:tmp '.azuredevops.json') -Encoding utf8
            $script:sub = $sub
        }
        AfterAll { Remove-Item -Recurse -Force -LiteralPath $script:tmp }

        It 'finds config by walking up from a subdirectory' {
            $cfg = Resolve-AzdoConfig -StartDir $script:sub
            $cfg.org | Should -Be 'https://dev.azure.com/contoso'
            $cfg.defaultTargetBranch | Should -Be 'main-api'
        }
        It 'throws a clear error when no config is found' {
            $orphan = Join-Path ([System.IO.Path]::GetTempPath()) ([guid]::NewGuid().ToString('N'))
            New-Item -ItemType Directory -Force -Path $orphan | Out-Null
            $anc = Get-Item -LiteralPath $orphan
            $ancestorHasConfig = $false
            while ($null -ne $anc) {
                if (Test-Path -LiteralPath (Join-Path $anc.FullName '.azuredevops.json')) { $ancestorHasConfig = $true; break }
                $anc = $anc.Parent
            }
            $ancestorHasConfig | Should -BeFalse -Because 'an ancestor .azuredevops.json would defeat the not-found test; relocate the orphan dir'
            { Resolve-AzdoConfig -StartDir $orphan } | Should -Throw '*.azuredevops.json*'
            Remove-Item -Recurse -Force -LiteralPath $orphan
        }
    }

    Context 'Invoke-Main validation and dry-run' {
        BeforeAll {
            $script:cfgDir = Join-Path ([System.IO.Path]::GetTempPath()) ("azdoprdry_" + [guid]::NewGuid().ToString('N'))
            New-Item -ItemType Directory -Force -Path $script:cfgDir | Out-Null
            @{
                org = 'https://dev.azure.com/contoso'; project = 'Proj'; patEnvVar = 'TEST_FAKE_PAT'
                defaultTargetBranch = 'main-api'
            } | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $script:cfgDir '.azuredevops.json') -Encoding utf8
            $script:cfgPath = Join-Path $script:cfgDir '.azuredevops.json'
        }
        AfterAll { Remove-Item -Recurse -Force -LiteralPath $script:cfgDir }

        It 'dry-run builds and returns the plan, sends nothing' {
            $env:TEST_FAKE_PAT = 'x'
            $out = Invoke-Main -Title 'Tëst' -Description 'Brödtext med åäö' `
                -SourceBranch 'feature/x' -TargetBranch 'main-api' -Repository 'NG-Mobilise' `
                -ConfigPath $script:cfgPath -DryRun
            $out.Method | Should -Be 'POST'
            $out.Url | Should -Match '/_apis/git/repositories/NG-Mobilise/pullrequests'
            ($out.Json | ConvertFrom-Json).sourceRefName | Should -Be 'refs/heads/feature/x'
            Remove-Item Env:TEST_FAKE_PAT
        }
        It 'falls back to defaultTargetBranch from config when -TargetBranch is omitted' {
            $env:TEST_FAKE_PAT = 'x'
            $out = Invoke-Main -Title T -Description D -SourceBranch 'feature/x' -Repository R `
                -ConfigPath $script:cfgPath -DryRun
            ($out.Json | ConvertFrom-Json).targetRefName | Should -Be 'refs/heads/main-api'
            Remove-Item Env:TEST_FAKE_PAT
        }
        It 'throws when -Title is missing' {
            $env:TEST_FAKE_PAT = 'x'
            { Invoke-Main -Description D -SourceBranch s -TargetBranch t -Repository R -ConfigPath $script:cfgPath -DryRun } |
                Should -Throw '*-Title*'
            Remove-Item Env:TEST_FAKE_PAT
        }
        It 'throws when -Description is missing' {
            $env:TEST_FAKE_PAT = 'x'
            { Invoke-Main -Title T -SourceBranch s -TargetBranch t -Repository R -ConfigPath $script:cfgPath -DryRun } |
                Should -Throw '*-Description*'
            Remove-Item Env:TEST_FAKE_PAT
        }
        It 'throws when the source branch equals the target branch' {
            $env:TEST_FAKE_PAT = 'x'
            { Invoke-Main -Title T -Description D -SourceBranch 'main-api' -TargetBranch 'main-api' -Repository R -ConfigPath $script:cfgPath -DryRun } |
                Should -Throw '*same*'
            Remove-Item Env:TEST_FAKE_PAT
        }
    }

    Context 'Invoke-Main live path (mocked git + REST functions)' {
        BeforeAll {
            $script:cfgDir2 = Join-Path ([System.IO.Path]::GetTempPath()) ("azdoprlive_" + [guid]::NewGuid().ToString('N'))
            New-Item -ItemType Directory -Force -Path $script:cfgDir2 | Out-Null
            @{
                org = 'https://dev.azure.com/contoso'; project = 'Proj'; patEnvVar = 'TEST_FAKE_PAT'
                defaultTargetBranch = 'main-api'
            } | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $script:cfgDir2 '.azuredevops.json') -Encoding utf8
            $script:cfgPath2 = Join-Path $script:cfgDir2 '.azuredevops.json'
        }
        AfterAll { Remove-Item -Recurse -Force -LiteralPath $script:cfgDir2 }

        It 'hard-errors when the source branch is not pushed to the remote' {
            Mock Resolve-AzdoRepository { 'R' }
            Mock Test-AzdoBranchPushed { [pscustomobject]@{ Pushed = $false; UpToDate = $false; RemoteSha = ''; LocalSha = 'abc123' } }
            $env:TEST_FAKE_PAT = 'x'
            { Invoke-Main -Title T -Description D -SourceBranch 'feature/x' -TargetBranch 'main-api' -ConfigPath $script:cfgPath2 } |
                Should -Throw '*push*'
            Remove-Item Env:TEST_FAKE_PAT
        }
        It 'hard-errors when the remote branch is behind local (not up to date)' {
            Mock Resolve-AzdoRepository { 'R' }
            Mock Test-AzdoBranchPushed { [pscustomobject]@{ Pushed = $true; UpToDate = $false; RemoteSha = 'old'; LocalSha = 'new' } }
            $env:TEST_FAKE_PAT = 'x'
            { Invoke-Main -Title T -Description D -SourceBranch 'feature/x' -TargetBranch 'main-api' -ConfigPath $script:cfgPath2 } |
                Should -Throw '*push*'
            Remove-Item Env:TEST_FAKE_PAT
        }
        It 'returns the existing PR (and warns) when an active PR already exists' {
            Mock Resolve-AzdoRepository { 'R' }
            Mock Test-AzdoBranchPushed { [pscustomobject]@{ Pushed = $true; UpToDate = $true; RemoteSha = 'a'; LocalSha = 'a' } }
            Mock Find-AzdoActivePr { [pscustomobject]@{ pullRequestId = 55; title = 'existing' } }
            Mock Invoke-AzdoPrAndVerify { throw 'should not create when one exists' }
            $env:TEST_FAKE_PAT = 'x'; $w = $null
            $r = Invoke-Main -Title T -Description D -SourceBranch 'feature/x' -TargetBranch 'main-api' -Repository R `
                -ConfigPath $script:cfgPath2 -WarningVariable w 3>$null
            $r.id | Should -Be 55
            ($w -join ' ') | Should -Match 'already exists'
            Remove-Item Env:TEST_FAKE_PAT
        }
        It 'creates the PR and returns its id/url when none exists' {
            Mock Resolve-AzdoRepository { 'R' }
            Mock Test-AzdoBranchPushed { [pscustomobject]@{ Pushed = $true; UpToDate = $true; RemoteSha = 'a'; LocalSha = 'a' } }
            Mock Find-AzdoActivePr { $null }
            Mock Invoke-AzdoPrAndVerify { [pscustomobject]@{ id = 77; url = 'https://dev.azure.com/contoso/Proj/_git/R/pullrequest/77' } }
            $env:TEST_FAKE_PAT = 'x'
            $r = Invoke-Main -Title T -Description D -SourceBranch 'feature/x' -TargetBranch 'main-api' -Repository R -ConfigPath $script:cfgPath2
            $r.id | Should -Be 77
            $r.url | Should -Match '/pullrequest/77'
            Remove-Item Env:TEST_FAKE_PAT
        }
    }

    Context 'Invoke-AzdoPrAndVerify (mocked HTTP)' {
        BeforeAll {
            $script:plan = [pscustomobject]@{
                Method = 'POST'
                Url = 'https://dev.azure.com/contoso/Proj/_apis/git/repositories/R/pullrequests?api-version=7.1'
                ContentType = 'application/json; charset=utf-8'
                Body = [pscustomobject]@{ title = 'T' }
                Json = '{}'; BodyBytes = [byte[]]@(); BodyByteCount = 0
            }
        }

        It 'POSTs, verifies via re-fetch, and returns id and human url' {
            Mock Invoke-RestMethod -ParameterFilter { $Method -eq 'POST' } -MockWith {
                [pscustomobject]@{
                    pullRequestId = 100; title = 'T'; status = 'active'; isDraft = $false
                    sourceRefName = 'refs/heads/s'; targetRefName = 'refs/heads/t'
                    repository = [pscustomobject]@{ id = 'repo-guid'; project = [pscustomobject]@{ id = 'proj-guid' } }
                }
            }
            Mock Invoke-RestMethod -ParameterFilter { $Method -eq 'Get' } -MockWith {
                [pscustomobject]@{ pullRequestId = 100; title = 'T'; status = 'active'; isDraft = $false }
            }
            $env:TEST_FAKE_PAT = 'x'
            $r = Invoke-AzdoPrAndVerify -Plan $script:plan -PatEnvVar 'TEST_FAKE_PAT' `
                -Org 'https://dev.azure.com/contoso' -Project 'Proj' -Repository 'R'
            $r.id | Should -Be 100
            $r.url | Should -Be 'https://dev.azure.com/contoso/Proj/_git/R/pullrequest/100'
            Remove-Item Env:TEST_FAKE_PAT
        }

        It 'surfaces a clear error on a non-2xx response' {
            Mock Invoke-RestMethod { throw [System.Exception]::new('Remote 400: TF401179 active PR exists') }
            $env:TEST_FAKE_PAT = 'x'
            { Invoke-AzdoPrAndVerify -Plan $script:plan -PatEnvVar 'TEST_FAKE_PAT' `
                -Org 'https://dev.azure.com/contoso' -Project 'Proj' -Repository 'R' } |
                Should -Throw '*TF401179*'
            Remove-Item Env:TEST_FAKE_PAT
        }

        It 'links work items best-effort and warns (does not fail the PR) when a link fails' {
            Mock Invoke-RestMethod -ParameterFilter { $Method -eq 'POST' } -MockWith {
                [pscustomobject]@{
                    pullRequestId = 200; title = 'T'; status = 'active'; isDraft = $false
                    repository = [pscustomobject]@{ id = 'repo-guid'; project = [pscustomobject]@{ id = 'proj-guid' } }
                }
            }
            # The work-item link PATCH fails; the verify GET succeeds.
            Mock Invoke-RestMethod -ParameterFilter { $Method -eq 'Patch' } -MockWith { throw 'link failed' }
            Mock Invoke-RestMethod -ParameterFilter { $Method -eq 'Get' } -MockWith {
                [pscustomobject]@{ pullRequestId = 200; title = 'T'; status = 'active'; isDraft = $false }
            }
            $env:TEST_FAKE_PAT = 'x'; $w = $null
            $r = Invoke-AzdoPrAndVerify -Plan $script:plan -PatEnvVar 'TEST_FAKE_PAT' `
                -Org 'https://dev.azure.com/contoso' -Project 'Proj' -Repository 'R' `
                -WorkItems @(123) -WarningVariable w 3>$null
            $r.id | Should -Be 200
            ($w -join ' ') | Should -Match '123'
            Remove-Item Env:TEST_FAKE_PAT
        }
    }
}
