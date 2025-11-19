<#
.SYNOPSIS
    Full automation script for deploying the Project Management System to AWS EC2
    using Terraform + Ansible from a Windows workstation.

.DESCRIPTION
    This script follows the deployment contract documented in deployment.md.
    It will:
      1. Ensure required tooling (winget, OpenSSH, AWS CLI, Terraform, Python, Ansible).
      2. Generate/import the EC2 SSH key pair.
      3. Update Terraform variables and run init/plan/apply.
      4. Collect Terraform outputs (public IP / DNS).
      5. Materialize Ansible vars from user-provided secrets.
      6. Run the Ansible playbook to configure and deploy the MERN stack.

    All steps are logged to the logs/ directory for later review.

.PARAMETER AwsProfile
    AWS CLI profile name to use for Terraform + AWS CLI commands.

.PARAMETER AwsRegion
    Target AWS region (used for terraform.tfvars and key import).

.PARAMETER InstanceType
    EC2 instance type to provision.

.PARAMETER AmiId
    Ubuntu 22.04 AMI to use. Defaults to us-east-1 image.

.PARAMETER KeyName
    Name of the EC2 key pair. The local private key is stored as ~/.ssh/<KeyName>.pem

.PARAMETER MongoUri
    MongoDB connection string to inject into the backend .env file (required).

.PARAMETER AccessTokenSecret / RefreshTokenSecret
    JWT secrets for backend auth. Leave empty to auto-generate secure values.

.PARAMETER MailtrapUser / MailtrapPass
    Credentials for transactional email via Mailtrap.

.PARAMETER ForgotPasswordRedirectUrl
    Optional override for FORGOT_PASSWORD_REDIRECT_URL. Defaults to a dynamic
    value resolved on the EC2 host.

.PARAMETER AutoApproveTerraform
    When supplied, Terraform apply runs without interactive approval.

.PARAMETER SkipTerraform
    When supplied, Terraform phase is skipped (expects infrastructure already provisioned).

.PARAMETER SkipAnsible
    When supplied, Ansible phase is skipped.

.PARAMETER SkipPrereqInstall
    Skip automatic installation of tooling (useful inside pre-configured CI shells).
#>
param(
    [string]$AwsProfile = "default",
    [string]$AwsRegion = "us-east-1",
    [string]$InstanceType = "t2.medium",
    [string]$AmiId = "ami-0c7217cdde317cfec",
    [string]$KeyName = "project-management-key",
    [string]$MongoUri,
    [string]$AccessTokenSecret,
    [string]$RefreshTokenSecret,
    [string]$MailtrapUser,
    [string]$MailtrapPass,
    [string]$MailtrapHost = "smtp.mailtrap.io",
    [int]$MailtrapPort = 2525,
    [string]$ForgotPasswordRedirectUrl,
    [switch]$AutoApproveTerraform,
    [switch]$SkipTerraform,
    [switch]$SkipAnsible,
    [switch]$SkipPrereqInstall
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$ScriptRoot = Split-Path -Parent $MyInvocation.MyCommand.Path
$RepoRoot = (Resolve-Path (Join-Path $ScriptRoot "..")).Path
$TerraformDir = Join-Path $RepoRoot "Terraform"
$AnsibleDir = Join-Path $RepoRoot "ansible"
$LogDir = Join-Path $RepoRoot "logs"
New-Item -ItemType Directory -Force -Path $LogDir | Out-Null
$LogFile = Join-Path $LogDir ("deploy-" + (Get-Date -Format "yyyyMMdd-HHmmss") + ".log")

Start-Transcript -Path $LogFile | Out-Null

function Write-Step {
    param([string]$Message)
    $timestamp = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
    Write-Host "[$timestamp] $Message"
}

function Invoke-Step {
    param(
        [string]$Name,
        [scriptblock]$Action
    )
    Write-Step "➡️  $Name"
    $result = & $Action
    Write-Step "✅ $Name"
    return $result
}

function Ensure-Command {
    param(
        [string]$CommandName,
        [scriptblock]$InstallAction,
        [switch]$SkipInstall
    )
    if (Get-Command $CommandName -ErrorAction SilentlyContinue) {
        Write-Step "$CommandName already available."
    } elseif ($SkipInstall) {
        throw "$CommandName is missing and SkipPrereqInstall is set."
    } else {
        Write-Step "Installing $CommandName..."
        & $InstallAction
    }
}

function Ensure-Winget {
    if (-not (Get-Command winget -ErrorAction SilentlyContinue)) {
        throw "winget is required. Install 'App Installer' from the Microsoft Store and rerun."
    }
}

function Install-With-Winget {
    param([string]$PackageId, [string]$DisplayName)
    Write-Step "Installing/Upgrading $DisplayName via winget..."
    winget install --id $PackageId -e --silent --accept-package-agreements --accept-source-agreements | Out-Null
}

function Ensure-OpenSSHClient {
    $feature = Get-WindowsCapability -Online | Where-Object { $_.Name -like "OpenSSH.Client*" }
    if ($feature.State -ne "Installed") {
        Write-Step "Enabling OpenSSH Client optional feature..."
        Add-WindowsCapability -Online -Name $feature.Name | Out-Null
    } else {
        Write-Step "OpenSSH Client already enabled."
    }
}

function New-RandomSecret {
    param([int]$Bytes = 48)
    $buffer = New-Object byte[] $Bytes
    [System.Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($buffer)
    return [System.BitConverter]::ToString($buffer).Replace("-", "")
}

function Ensure-SshKey {
    param(
        [string]$KeyName,
        [string]$Region,
        [string]$Profile
    )

    $sshDir = Join-Path $env:USERPROFILE ".ssh"
    New-Item -ItemType Directory -Force -Path $sshDir | Out-Null
    $keyPath = Join-Path $sshDir ($KeyName + ".pem")
    $pubPath = $keyPath + ".pub"

    if (Test-Path $keyPath) {
        Write-Step "SSH private key already exists at $keyPath"
    } else {
        Write-Step "Generating SSH key pair $KeyName..."
        ssh-keygen -t rsa -b 4096 -m PEM -f $keyPath -N "" | Out-Null
    }

    Write-Step "Ensuring AWS key pair '$KeyName' exists..."
    $importNeeded = $false
    try {
        aws ec2 describe-key-pairs --key-names $KeyName --profile $Profile --region $Region | Out-Null
        Write-Step "AWS key pair $KeyName already registered."
    } catch {
        $importNeeded = $true
    }

    if ($importNeeded) {
        Write-Step "Importing local key to AWS..."
        aws ec2 import-key-pair `
            --key-name $KeyName `
            --public-key-material "fileb://$pubPath" `
            --profile $Profile `
            --region $Region | Out-Null
    }

    return $keyPath
}

function Update-TerraformVars {
    param(
        [string]$Path,
        [string]$Region,
        [string]$InstanceType,
        [string]$AmiId,
        [string]$KeyName
    )

    $content = @"
aws_region    = "$Region"
instance_type = "$InstanceType"
ami_id        = "$AmiId"
key_name      = "$KeyName"
"@
    Set-Content -Path $Path -Value $content -Encoding UTF8
    Write-Step "Updated terraform.tfvars with region=$Region, instance=$InstanceType, ami=$AmiId, key=$KeyName"
}

function Write-AnsibleVars {
    param(
        [string]$Path,
        [string]$MongoUri,
        [string]$AccessSecret,
        [string]$RefreshSecret,
        [string]$MailtrapHost,
        [int]$MailtrapPort,
        [string]$MailtrapUser,
        [string]$MailtrapPass,
        [string]$ForgotPasswordRedirectUrl
    )

    $redirectUrl = if ([string]::IsNullOrWhiteSpace($ForgotPasswordRedirectUrl)) {
        "http://{{ ansible_default_ipv4.address }}/reset-password"
    } else {
        $ForgotPasswordRedirectUrl
    }

    $vars = @"
mongodb_uri: "$MongoUri"
access_token_secret: "$AccessSecret"
refresh_token_secret: "$RefreshSecret"
access_token_expiry: "15m"
refresh_token_expiry: "7d"
mailtrap_host: "$MailtrapHost"
mailtrap_port: "$MailtrapPort"
mailtrap_user: "$MailtrapUser"
mailtrap_pass: "$MailtrapPass"
forgot_password_redirect_url: "$redirectUrl"
"@
    Set-Content -Path $Path -Value $vars -Encoding UTF8
    Write-Step "Wrote Ansible vars file (secrets stored locally at $Path)."
}

function Ensure-Prerequisites {
    param([switch]$SkipInstall)

    Ensure-Winget
    Ensure-OpenSSHClient

    Ensure-Command -CommandName "aws" -SkipInstall:$SkipInstall -InstallAction {
        Install-With-Winget -PackageId "Amazon.AWSCLI" -DisplayName "AWS CLI v2"
    }

    Ensure-Command -CommandName "terraform" -SkipInstall:$SkipInstall -InstallAction {
        Install-With-Winget -PackageId "Hashicorp.Terraform" -DisplayName "Terraform"
    }

    Ensure-Command -CommandName "python" -SkipInstall:$SkipInstall -InstallAction {
        Install-With-Winget -PackageId "Python.Python.3.11" -DisplayName "Python 3.11"
    }

    Ensure-Command -CommandName "pip" -SkipInstall:$SkipInstall -InstallAction {
        python -m ensurepip --upgrade | Out-Null
    }

    Ensure-Command -CommandName "ansible" -SkipInstall:$SkipInstall -InstallAction {
        python -m pip install --upgrade pip ansible | Out-Null
    }
}

try {
    Write-Step "Logs streaming to $LogFile"

    if (-not $MongoUri) {
        $MongoUri = Read-Host "Enter MongoDB connection string (MONGO_URI)"
    }
    if (-not $MongoUri) {
        throw "Mongo URI is required."
    }

    if (-not $AccessTokenSecret) {
        $AccessTokenSecret = Read-Host "Enter ACCESS_TOKEN_SECRET (leave blank to auto-generate)"
        if (-not $AccessTokenSecret) {
            $AccessTokenSecret = New-RandomSecret
            Write-Step "Generated secure ACCESS_TOKEN_SECRET."
        }
    }
    if (-not $RefreshTokenSecret) {
        $RefreshTokenSecret = Read-Host "Enter REFRESH_TOKEN_SECRET (leave blank to auto-generate)"
        if (-not $RefreshTokenSecret) {
            $RefreshTokenSecret = New-RandomSecret
            Write-Step "Generated secure REFRESH_TOKEN_SECRET."
        }
    }
    if (-not $MailtrapUser) {
        $MailtrapUser = Read-Host "Enter Mailtrap SMTP username"
    }
    if (-not $MailtrapPass) {
        $MailtrapPass = Read-Host "Enter Mailtrap SMTP password"
    }

    Invoke-Step "Checking prerequisites" {
        Ensure-Prerequisites -SkipInstall:$SkipPrereqInstall
    }

    $env:AWS_PROFILE = $AwsProfile
    $env:AWS_REGION = $AwsRegion

    $sshKeyPath = Invoke-Step "Ensure SSH key pair" {
        Ensure-SshKey -KeyName $KeyName -Region $AwsRegion -Profile $AwsProfile
    }

    $tfVarsPath = Join-Path $TerraformDir "terraform.tfvars"
    Invoke-Step "Update Terraform variables" {
        Update-TerraformVars -Path $tfVarsPath -Region $AwsRegion -InstanceType $InstanceType -AmiId $AmiId -KeyName $KeyName
    }

    $publicIp = $null
    $publicDns = $null

    if (-not $SkipTerraform) {
        Invoke-Step "Terraform init/plan/apply" {
            Push-Location $TerraformDir
            try {
                terraform init -input=false
                terraform plan -input=false
                if ($AutoApproveTerraform) {
                    terraform apply -input=false -auto-approve
                } else {
                    terraform apply -input=false
                }
                $tfOutput = terraform output -json | ConvertFrom-Json
                $script:publicIp = $tfOutput.server_public_ip.value
                $script:publicDns = $tfOutput.server_public_dns.value
            } finally {
                Pop-Location
            }
        }
    } else {
        Write-Step "Skipping Terraform as requested."
        if (Test-Path (Join-Path $AnsibleDir "inventory.ini")) {
            $inventory = Get-Content (Join-Path $AnsibleDir "inventory.ini") | Select-String -Pattern "^\d"
            if ($inventory) {
                $script:publicIp = ($inventory -split "\s+")[0]
            }
        }
    }

    if (-not $publicIp) {
        if (Test-Path (Join-Path $AnsibleDir "inventory.ini")) {
            $firstHostLine = Get-Content (Join-Path $AnsibleDir "inventory.ini") | Where-Object { $_ -and -not $_.StartsWith("[") } | Select-Object -First 1
            if ($firstHostLine) {
                $publicIp = ($firstHostLine -split "\s+")[0]
            }
        }
    }

    $varsPath = Join-Path $AnsibleDir "vars.yml"
    Invoke-Step "Generate Ansible vars" {
        Write-AnsibleVars -Path $varsPath `
            -MongoUri $MongoUri `
            -AccessSecret $AccessTokenSecret `
            -RefreshSecret $RefreshTokenSecret `
            -MailtrapHost $MailtrapHost `
            -MailtrapPort $MailtrapPort `
            -MailtrapUser $MailtrapUser `
            -MailtrapPass $MailtrapPass `
            -ForgotPasswordRedirectUrl $ForgotPasswordRedirectUrl
    }

    if (-not $SkipAnsible) {
        Invoke-Step "Run Ansible playbook" {
            Push-Location $AnsibleDir
            try {
                $env:ANSIBLE_HOST_KEY_CHECKING = "False"
                ansible-playbook -i inventory.ini playbook.yml
            } finally {
                Pop-Location
            }
        }
    } else {
        Write-Step "Skipping Ansible as requested."
    }

    Write-Step "Deployment summary:"
    Write-Step "  AWS Profile: $AwsProfile"
    Write-Step "  Region: $AwsRegion"
    if ($publicIp) {
        Write-Step "  Public IP: $publicIp"
        Write-Step "  Frontend URL: http://$publicIp"
        Write-Step "  Backend API: http://$publicIp/api"
    }
    Write-Step "  SSH Key: $sshKeyPath"
    Write-Step "Done! Review log file at $LogFile for full details."
}
catch {
    Write-Step "❌ Deployment failed: $_"
    throw
}
finally {
    Stop-Transcript | Out-Null
}

